import AppKit
import CoreGraphics
import Foundation

public enum GlobalPointerEventKind: String, Sendable, Equatable {
    case mouseMoved
    case mouseDragged
    case leftMouseDown
    case leftMouseUp
    case rightMouseDown
    case rightMouseUp
    case otherMouseDown
    case otherMouseUp
    case scrollWheel
}

public struct NormalizedPointerEvent: Sendable, Equatable {
    public var displayID: DisplayID
    public var normalizedX: Double
    public var normalizedY: Double
    public var globalX: Double
    public var globalY: Double
    public var leftDown: Bool
    public var kind: GlobalPointerEventKind
    public var scrollDeltaX: Double
    public var scrollDeltaY: Double

    public init(
        displayID: DisplayID,
        normalizedX: Double,
        normalizedY: Double,
        globalX: Double,
        globalY: Double,
        leftDown: Bool,
        kind: GlobalPointerEventKind,
        scrollDeltaX: Double = 0,
        scrollDeltaY: Double = 0
    ) {
        self.displayID = displayID
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.globalX = globalX
        self.globalY = globalY
        self.leftDown = leftDown
        self.kind = kind
        self.scrollDeltaX = scrollDeltaX
        self.scrollDeltaY = scrollDeltaY
    }

    public var normalizedPoint: CGPoint {
        CGPoint(x: normalizedX, y: normalizedY)
    }
}

private final class GlobalEventMonitorToken: @unchecked Sendable {
    private var monitor: Any?
    private let lock = NSLock()

    init(monitor: Any) {
        self.monitor = monitor
    }

    func remove() {
        lock.lock()
        let monitor = self.monitor
        self.monitor = nil
        lock.unlock()
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

/// Low-overhead global cursor tracker. Monitors exist only while explicitly started and are
/// removed immediately on pause/stop, so a paused wallpaper has zero input wakeups.
@MainActor
public final class GlobalInputTracker {
    public private(set) var displays: [DisplayDescriptor]
    public private(set) var isTracking = false
    public var windowSnapshotProvider: (any WindowSnapshotProvider)?
    public var onPointerEvent: (@MainActor @Sendable (NormalizedPointerEvent) -> Void)?

    private var monitorTokens: [GlobalEventMonitorToken] = []
    private var wantsTracking = false
    private var isPaused = false
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var otherButtonDown = false
    private var lastDispatchedMoveTime: CFTimeInterval = 0
    private var lastDispatchedMovePoint: CGPoint = .init(x: -10_000, y: -10_000)
    private var cachedWindows: [WindowSnapshot] = []
    private var cachedWindowsTime: CFTimeInterval = -1
    private var workspaceObservers: [any NSObjectProtocol] = []
    /// Cache TTL for real CGWindowList snapshots to eliminate multi-millisecond WindowServer IPC on clicks/drags.
    public var windowSnapshotCacheTTL: TimeInterval = 0.25

    public init(
        displays: [DisplayDescriptor] = [],
        windowSnapshotProvider: (any WindowSnapshotProvider)? = nil
    ) {
        self.displays = displays.sorted { $0.id < $1.id }
        self.windowSnapshotProvider = windowSnapshotProvider
    }

    public func updateDisplays(_ displays: [DisplayDescriptor]) {
        self.displays = displays.sorted { $0.id < $1.id }
    }

    public func start() {
        wantsTracking = true
        installMonitorsIfNeeded()
    }

    public func stop() {
        wantsTracking = false
        removeMonitors()
    }

    public func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            removeMonitors()
        } else if wantsTracking {
            installMonitorsIfNeeded()
        }
    }

    /// Pure normalization helper used by both the native monitor and deterministic tests.
    public static func normalizedEvent(
        globalPoint: CGPoint,
        kind: GlobalPointerEventKind,
        leftDown: Bool,
        scrollDeltaX: Double = 0,
        scrollDeltaY: Double = 0,
        displays: [DisplayDescriptor]
    ) -> NormalizedPointerEvent? {
        for display in displays {
            guard let normalized = display.normalizedPoint(forGlobalPoint: globalPoint) else { continue }
            return NormalizedPointerEvent(
                displayID: display.id,
                normalizedX: Double(normalized.x),
                normalizedY: Double(normalized.y),
                globalX: Double(globalPoint.x),
                globalY: Double(globalPoint.y),
                leftDown: leftDown,
                kind: kind,
                scrollDeltaX: scrollDeltaX,
                scrollDeltaY: scrollDeltaY
            )
        }
        return nil
    }

    /// Returns the topmost eligible regular application window covering `globalPoint`,
    /// excluding Kabe itself and non-`.regular` system chrome/overlays.
    public static func occludingWindow(
        at globalPoint: CGPoint,
        windows: [WindowSnapshot],
        configuration: OcclusionConfiguration = OcclusionConfiguration(),
        currentProcessID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> WindowSnapshot? {
        windows.first { window in
            guard window.isOnScreen,
                  window.isRegularApplication,
                  window.alpha > 0.01,
                  window.bounds.width > 0,
                  window.bounds.height > 0,
                  window.layer >= 0,
                  window.ownerPID <= 0 || window.ownerPID != currentProcessID,
                  !configuration.ignoredOwnerNames.contains(where: {
                      $0.caseInsensitiveCompare(window.ownerName) == .orderedSame
                  }),
                  !(window.bundleIdentifier.map { bid in
                      OcclusionConfiguration.defaultIgnoredBundleIdentifiers.contains(where: {
                          $0.caseInsensitiveCompare(bid) == .orderedSame
                      })
                  } ?? false)
            else {
                return false
            }
            return window.bounds.contains(globalPoint)
        }
    }

    /// Returns `true` when `globalPoint` hits the unobstructed desktop (no regular app window covers it).
    public static func isDesktopPoint(
        _ globalPoint: CGPoint,
        windows: [WindowSnapshot],
        configuration: OcclusionConfiguration = OcclusionConfiguration(),
        currentProcessID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        occludingWindow(
            at: globalPoint,
            windows: windows,
            configuration: configuration,
            currentProcessID: currentProcessID
        ) == nil
    }

    public func invalidateWindowSnapshotCache() {
        cachedWindowsTime = -1
        cachedWindows.removeAll(keepingCapacity: true)
    }

    public func isPointOnEmptyDesktop(_ globalPoint: CGPoint) -> Bool {
        guard let windowSnapshotProvider else { return true }
        let useCache = (windowSnapshotProvider is CGWindowSnapshotProvider) && windowSnapshotCacheTTL > 0
        if useCache {
            let now = CACurrentMediaTime()
            if cachedWindowsTime >= 0 && (now - cachedWindowsTime) < windowSnapshotCacheTTL {
                return Self.isDesktopPoint(globalPoint, windows: cachedWindows)
            }
            let fresh = windowSnapshotProvider.snapshotWindows()
            cachedWindows = fresh
            cachedWindowsTime = now
            return Self.isDesktopPoint(globalPoint, windows: fresh)
        }
        return Self.isDesktopPoint(globalPoint, windows: windowSnapshotProvider.snapshotWindows())
    }

    /// Test seam and shared implementation for native NSEvent input. Unlike `start()`, this
    /// method does not require accessibility/event-tapping permission and is deterministic.
    public func processEvent(
        globalPoint: CGPoint,
        kind: GlobalPointerEventKind,
        scrollDeltaX: Double = 0,
        scrollDeltaY: Double = 0
    ) {
        let resolvedKind: GlobalPointerEventKind
        var resolvedScrollX = scrollDeltaX
        var resolvedScrollY = scrollDeltaY

        switch kind {
        case .mouseMoved:
            resolvedKind = .mouseMoved
        case .leftMouseDown:
            if isPointOnEmptyDesktop(globalPoint) {
                leftButtonDown = true
                resolvedKind = .leftMouseDown
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .leftMouseUp:
            if leftButtonDown {
                leftButtonDown = false
                resolvedKind = .leftMouseUp
            } else if isPointOnEmptyDesktop(globalPoint) {
                leftButtonDown = false
                resolvedKind = .leftMouseUp
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .mouseDragged:
            if leftButtonDown || rightButtonDown || otherButtonDown || isPointOnEmptyDesktop(globalPoint) {
                resolvedKind = .mouseDragged
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .rightMouseDown:
            if isPointOnEmptyDesktop(globalPoint) {
                rightButtonDown = true
                resolvedKind = .rightMouseDown
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .rightMouseUp:
            if rightButtonDown || isPointOnEmptyDesktop(globalPoint) {
                rightButtonDown = false
                resolvedKind = .rightMouseUp
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .otherMouseDown:
            if isPointOnEmptyDesktop(globalPoint) {
                otherButtonDown = true
                resolvedKind = .otherMouseDown
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .otherMouseUp:
            if otherButtonDown || isPointOnEmptyDesktop(globalPoint) {
                otherButtonDown = false
                resolvedKind = .otherMouseUp
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        case .scrollWheel:
            if isPointOnEmptyDesktop(globalPoint) {
                resolvedKind = .scrollWheel
            } else {
                resolvedKind = .mouseMoved
                resolvedScrollX = 0
                resolvedScrollY = 0
            }
        }

        guard let event = Self.normalizedEvent(
            globalPoint: globalPoint,
            kind: resolvedKind,
            leftDown: leftButtonDown,
            scrollDeltaX: resolvedScrollX,
            scrollDeltaY: resolvedScrollY,
            displays: displays
        ) else { return }
        onPointerEvent?(event)
    }

    private func installMonitorsIfNeeded() {
        guard wantsTracking, !isPaused, !isTracking else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
            .scrollWheel,
        ]
        let wsCenter = NSWorkspace.shared.notificationCenter
        let invalidateNames: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ]
        for name in invalidateNames {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidateWindowSnapshotCache() }
            }
            workspaceObservers.append(obs)
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let location = NSEvent.mouseLocation
            let kind = GlobalInputTracker.kind(for: event.type)
            let scrollX = event.type == .scrollWheel ? Double(event.scrollingDeltaX) : 0
            let scrollY = event.type == .scrollWheel ? Double(event.scrollingDeltaY) : 0
            let dispatchDirect: @MainActor () -> Void = {
                guard let self else { return }
                // Coalesce high-polling-rate mouse moves (up to 1000Hz) to 120Hz with 0.5pt deadzone,
                // while forwarding clicks and releases immediately with zero Task allocation overhead.
                if kind == .mouseMoved || kind == .mouseDragged {
                    let now = CACurrentMediaTime()
                    let dx = abs(location.x - self.lastDispatchedMovePoint.x)
                    let dy = abs(location.y - self.lastDispatchedMovePoint.y)
                    if (dx < 0.5 && dy < 0.5) || (now - self.lastDispatchedMoveTime) < (1.0 / 120.0) {
                        return
                    }
                    self.lastDispatchedMoveTime = now
                    self.lastDispatchedMovePoint = location
                }
                self.processEvent(
                    globalPoint: location,
                    kind: kind,
                    scrollDeltaX: scrollX,
                    scrollDeltaY: scrollY
                )
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { dispatchDirect() }
            } else {
                Task { @MainActor in dispatchDirect() }
            }
        }) {
            monitorTokens.append(GlobalEventMonitorToken(monitor: monitor))
            isTracking = true
        }
    }

    private func removeMonitors() {
        for token in monitorTokens { token.remove() }
        monitorTokens.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers.removeAll()
        invalidateWindowSnapshotCache()
        isTracking = false
    }

    private static func kind(for eventType: NSEvent.EventType) -> GlobalPointerEventKind {
        switch eventType {
        case .mouseMoved: return .mouseMoved
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .mouseDragged
        case .leftMouseDown: return .leftMouseDown
        case .leftMouseUp: return .leftMouseUp
        case .rightMouseDown: return .rightMouseDown
        case .rightMouseUp: return .rightMouseUp
        case .otherMouseDown: return .otherMouseDown
        case .otherMouseUp: return .otherMouseUp
        case .scrollWheel: return .scrollWheel
        default: return .mouseMoved
        }
    }
}
