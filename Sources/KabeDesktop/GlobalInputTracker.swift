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
    private let remover: (Any) -> Void
    private let lock = NSLock()

    init(monitor: Any, remover: @escaping (Any) -> Void) {
        self.monitor = monitor
        self.remover = remover
    }

    func remove() {
        lock.lock()
        let monitor = self.monitor
        self.monitor = nil
        lock.unlock()
        if let monitor {
            remover(monitor)
        }
    }
}

private struct PendingMoveEvent {
    var globalPoint: CGPoint
    var kind: GlobalPointerEventKind
    var scrollDeltaX: Double
    var scrollDeltaY: Double
}

/// Low-overhead global cursor tracker. Monitors exist only while explicitly started and are
/// removed immediately on pause/stop, so a paused wallpaper has zero input wakeups.
@MainActor
public final class GlobalInputTracker {
    public private(set) var displays: [DisplayDescriptor]
    public private(set) var isTracking = false
    public private(set) var isPaused = false
    public var windowSnapshotProvider: (any WindowSnapshotProvider)?
    public var onPointerEvent: (@MainActor @Sendable (NormalizedPointerEvent) -> Void)?
    public var maxMoveRateHz: Double = 30
    public var moveDeadzonePoints: Double = 0.5

    private let monitorInstaller: (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any?
    private let monitorRemover: (Any) -> Void
    private var monitorTokens: [GlobalEventMonitorToken] = []
    private var wantsTracking = false
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var otherButtonDown = false
    private var hasDispatchedMoveEvent = false
    private var bypassMoveCoalescingOnce = false
    private var lastDispatchedMoveTime: CFTimeInterval = 0
    private var lastDispatchedMovePoint: CGPoint = .init(x: -10_000, y: -10_000)
    private var pendingMoveEvent: PendingMoveEvent?
    private var pendingMoveTimer: Timer?
    private var cachedWindows: [WindowSnapshot] = []
    private var cachedWindowsTime: CFTimeInterval = -1
    private var workspaceObservers: [any NSObjectProtocol] = []
    /// Cache TTL for real CGWindowList snapshots to eliminate multi-millisecond WindowServer IPC on clicks/drags.
    public var windowSnapshotCacheTTL: TimeInterval = 0.25

    public init(
        displays: [DisplayDescriptor] = [],
        windowSnapshotProvider: (any WindowSnapshotProvider)? = nil,
        maxMoveRateHz: Double = 30
    ) {
        self.displays = displays.sorted { $0.id < $1.id }
        self.windowSnapshotProvider = windowSnapshotProvider
        self.maxMoveRateHz = maxMoveRateHz
        monitorInstaller = { mask, handler in
            NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
        }
        monitorRemover = { monitor in
            NSEvent.removeMonitor(monitor)
        }
    }

    init(
        displays: [DisplayDescriptor] = [],
        windowSnapshotProvider: (any WindowSnapshotProvider)? = nil,
        monitorInstaller: @escaping (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any?,
        monitorRemover: @escaping (Any) -> Void
    ) {
        self.displays = displays.sorted { $0.id < $1.id }
        self.windowSnapshotProvider = windowSnapshotProvider
        self.monitorInstaller = monitorInstaller
        self.monitorRemover = monitorRemover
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
        let now = CACurrentMediaTime()
        if Self.isMoveKind(kind) {
            guard shouldDispatchMoveNow(
                globalPoint: globalPoint,
                kind: kind,
                scrollDeltaX: scrollDeltaX,
                scrollDeltaY: scrollDeltaY,
                now: now
            ) else { return }
        } else {
            cancelPendingMoveEvent()
            if Self.isButtonTransitionKind(kind) {
                bypassMoveCoalescingOnce = true
            }
        }

        let resolved = resolveEvent(
            globalPoint: globalPoint,
            kind: kind,
            scrollDeltaX: scrollDeltaX,
            scrollDeltaY: scrollDeltaY
        )
        if dispatchNormalizedEvent(
            globalPoint: globalPoint,
            kind: resolved.kind,
            scrollDeltaX: resolved.scrollDeltaX,
            scrollDeltaY: resolved.scrollDeltaY
        ) {
            recordPointerDelivery(at: globalPoint, time: now)
        }
    }

    private func resolveEvent(
        globalPoint: CGPoint,
        kind: GlobalPointerEventKind,
        scrollDeltaX: Double,
        scrollDeltaY: Double
    ) -> (kind: GlobalPointerEventKind, scrollDeltaX: Double, scrollDeltaY: Double) {
        switch kind {
        case .mouseMoved:
            return (.mouseMoved, scrollDeltaX, scrollDeltaY)
        case .leftMouseDown:
            if isPointOnEmptyDesktop(globalPoint) {
                leftButtonDown = true
                return (.leftMouseDown, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .leftMouseUp:
            if leftButtonDown {
                leftButtonDown = false
                return (.leftMouseUp, scrollDeltaX, scrollDeltaY)
            } else if isPointOnEmptyDesktop(globalPoint) {
                leftButtonDown = false
                return (.leftMouseUp, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .mouseDragged:
            if leftButtonDown || rightButtonDown || otherButtonDown || isPointOnEmptyDesktop(globalPoint) {
                return (.mouseDragged, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .rightMouseDown:
            if isPointOnEmptyDesktop(globalPoint) {
                rightButtonDown = true
                return (.rightMouseDown, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .rightMouseUp:
            if rightButtonDown || isPointOnEmptyDesktop(globalPoint) {
                rightButtonDown = false
                return (.rightMouseUp, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .otherMouseDown:
            if isPointOnEmptyDesktop(globalPoint) {
                otherButtonDown = true
                return (.otherMouseDown, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .otherMouseUp:
            if otherButtonDown || isPointOnEmptyDesktop(globalPoint) {
                otherButtonDown = false
                return (.otherMouseUp, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        case .scrollWheel:
            if isPointOnEmptyDesktop(globalPoint) {
                return (.scrollWheel, scrollDeltaX, scrollDeltaY)
            }
            return (.mouseMoved, 0, 0)
        }
    }

    private func dispatchNormalizedEvent(
        globalPoint: CGPoint,
        kind: GlobalPointerEventKind,
        scrollDeltaX: Double,
        scrollDeltaY: Double
    ) -> Bool {
        guard let event = Self.normalizedEvent(
            globalPoint: globalPoint,
            kind: kind,
            leftDown: leftButtonDown,
            scrollDeltaX: scrollDeltaX,
            scrollDeltaY: scrollDeltaY,
            displays: displays
        ) else { return false }
        onPointerEvent?(event)
        return true
    }

    private func shouldDispatchMoveNow(
        globalPoint: CGPoint,
        kind: GlobalPointerEventKind,
        scrollDeltaX: Double,
        scrollDeltaY: Double,
        now: CFTimeInterval
    ) -> Bool {
        if bypassMoveCoalescingOnce {
            bypassMoveCoalescingOnce = false
            cancelPendingMoveEvent()
            return true
        }
        let minimumInterval = minimumMoveInterval
        guard minimumInterval > 0, hasDispatchedMoveEvent else { return true }
        let elapsed = now - lastDispatchedMoveTime
        guard elapsed < minimumInterval else { return true }

        let deadzone = max(0, moveDeadzonePoints)
        let dx = abs(globalPoint.x - lastDispatchedMovePoint.x)
        let dy = abs(globalPoint.y - lastDispatchedMovePoint.y)
        guard dx >= deadzone || dy >= deadzone else { return false }

        pendingMoveEvent = PendingMoveEvent(
            globalPoint: globalPoint,
            kind: kind,
            scrollDeltaX: scrollDeltaX,
            scrollDeltaY: scrollDeltaY
        )
        schedulePendingMoveFlush(after: minimumInterval - elapsed)
        return false
    }

    private var minimumMoveInterval: CFTimeInterval {
        guard maxMoveRateHz.isFinite, maxMoveRateHz > 0 else { return 0 }
        return 1.0 / maxMoveRateHz
    }

    private static func isMoveKind(_ kind: GlobalPointerEventKind) -> Bool {
        kind == .mouseMoved || kind == .mouseDragged
    }

    private static func isButtonTransitionKind(_ kind: GlobalPointerEventKind) -> Bool {
        switch kind {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return true
        case .mouseMoved, .mouseDragged, .scrollWheel:
            return false
        }
    }

    private func schedulePendingMoveFlush(after delay: TimeInterval) {
        guard pendingMoveTimer == nil else { return }
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingMoveEvent()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingMoveTimer = timer
    }

    func flushPendingMoveEvent() {
        guard let pending = pendingMoveEvent else { return }
        pendingMoveEvent = nil
        pendingMoveTimer?.invalidate()
        pendingMoveTimer = nil
        let now = CACurrentMediaTime()
        let resolved = resolveEvent(
            globalPoint: pending.globalPoint,
            kind: pending.kind,
            scrollDeltaX: pending.scrollDeltaX,
            scrollDeltaY: pending.scrollDeltaY
        )
        if dispatchNormalizedEvent(
            globalPoint: pending.globalPoint,
            kind: resolved.kind,
            scrollDeltaX: resolved.scrollDeltaX,
            scrollDeltaY: resolved.scrollDeltaY
        ) {
            recordPointerDelivery(at: pending.globalPoint, time: now)
        }
    }

    private func cancelPendingMoveEvent() {
        pendingMoveEvent = nil
        pendingMoveTimer?.invalidate()
        pendingMoveTimer = nil
    }

    private func recordPointerDelivery(at point: CGPoint, time: CFTimeInterval) {
        hasDispatchedMoveEvent = true
        lastDispatchedMoveTime = time
        lastDispatchedMovePoint = point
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
        guard let monitor = monitorInstaller(mask, { [weak self] event in
            let location = NSEvent.mouseLocation
            let kind = GlobalInputTracker.kind(for: event.type)
            let scrollX = event.type == .scrollWheel ? Double(event.scrollingDeltaX) : 0
            let scrollY = event.type == .scrollWheel ? Double(event.scrollingDeltaY) : 0
            let dispatchDirect: @MainActor () -> Void = {
                guard let self else { return }
                // Coalesce high-polling-rate mouse moves while forwarding clicks and releases
                // immediately with zero Task allocation overhead.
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
        }) else { return }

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
        monitorTokens.append(GlobalEventMonitorToken(monitor: monitor, remover: monitorRemover))
        isTracking = true
    }

    private func removeMonitors() {
        for token in monitorTokens { token.remove() }
        monitorTokens.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers.removeAll()
        cancelPendingMoveEvent()
        bypassMoveCoalescingOnce = false
        hasDispatchedMoveEvent = false
        lastDispatchedMoveTime = 0
        lastDispatchedMovePoint = CGPoint(x: -10_000, y: -10_000)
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
