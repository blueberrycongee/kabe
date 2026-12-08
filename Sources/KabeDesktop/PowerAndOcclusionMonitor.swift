import AppKit
import CoreGraphics
import Foundation
import IOKit.ps
import KabeCore

public struct WindowSnapshot: Sendable, Equatable {
    public var windowID: UInt32
    public var ownerName: String
    public var bundleIdentifier: String?
    public var ownerPID: Int32
    public var bounds: CGRect
    public var layer: Int
    public var alpha: Double
    public var isOnScreen: Bool
    public var isRegularApplication: Bool
    public var isFocusedApplication: Bool

    public init(
        windowID: UInt32 = 0,
        ownerName: String,
        bundleIdentifier: String? = nil,
        ownerPID: Int32 = 0,
        bounds: CGRect,
        layer: Int = 0,
        alpha: Double = 1,
        isOnScreen: Bool = true,
        isRegularApplication: Bool = true,
        isFocusedApplication: Bool = false
    ) {
        self.windowID = windowID
        self.ownerName = ownerName
        self.bundleIdentifier = bundleIdentifier
        self.ownerPID = ownerPID
        self.bounds = bounds
        self.layer = layer
        self.alpha = alpha
        self.isOnScreen = isOnScreen
        self.isRegularApplication = isRegularApplication
        self.isFocusedApplication = isFocusedApplication
    }
}

public protocol WindowSnapshotProvider: Sendable {
    func snapshotWindows() -> [WindowSnapshot]
}

/// Real CGWindowList-backed provider. CGWindow bounds use a top-left main-display origin;
/// snapshots returned here are converted to the same bottom-left-origin coordinate space as
/// `NSScreen.frame`/`DisplayDescriptor` so geometry analysis is consistent.
public struct CGWindowSnapshotProvider: WindowSnapshotProvider {
    public init() {}

    public func snapshotWindows() -> [WindowSnapshot] {
        guard let rawWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let mainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        var runningApplications: [Int32: NSRunningApplication?] = [:]
        return rawWindows.compactMap { raw in
            guard let boundsDictionary = raw[kCGWindowBounds as String] as? [String: Any],
                  let x = numericValue(boundsDictionary["X"]),
                  let y = numericValue(boundsDictionary["Y"]),
                  let width = numericValue(boundsDictionary["Width"]),
                  let height = numericValue(boundsDictionary["Height"]),
                  width >= 10,
                  height >= 10 else {
                return nil
            }
            let alpha = numericValue(raw[kCGWindowAlpha as String]) ?? 1
            let isOnScreen = (raw[kCGWindowIsOnscreen as String] as? Bool) ?? true
            guard alpha > 0.01, isOnScreen else { return nil }
            let ownerPID = Int32(numericValue(raw[kCGWindowOwnerPID as String]) ?? 0)
            if ownerPID == currentProcessID { return nil }
            let ownerName = raw[kCGWindowOwnerName as String] as? String ?? ""
            let runningApp: NSRunningApplication?
            if ownerPID > 0 {
                if let cached = runningApplications[ownerPID] {
                    runningApp = cached
                } else {
                    let resolved = NSRunningApplication(processIdentifier: pid_t(ownerPID))
                    runningApplications[ownerPID] = .some(resolved)
                    runningApp = resolved
                }
            } else {
                runningApp = nil
            }
            // Ignore macOS system chrome (Dock/程序坞, Control Center, Notification Center, Window Server)
            // and transparent background utility overlays whose activationPolicy is not .regular.
            if let runningApp, runningApp.activationPolicy != .regular {
                return nil
            }
            let bundleIdentifier = runningApp?.bundleIdentifier
            let cgY = CGFloat(y)
            let cgHeight = CGFloat(height)
            let convertedBounds = CGRect(
                x: CGFloat(x),
                y: mainDisplayHeight - cgY - cgHeight,
                width: CGFloat(width),
                height: cgHeight
            )
            return WindowSnapshot(
                windowID: UInt32(numericValue(raw[kCGWindowNumber as String]) ?? 0),
                ownerName: ownerName,
                bundleIdentifier: bundleIdentifier,
                ownerPID: ownerPID,
                bounds: convertedBounds,
                layer: Int(numericValue(raw[kCGWindowLayer as String]) ?? 0),
                alpha: alpha,
                isOnScreen: isOnScreen,
                isRegularApplication: runningApp.map { $0.activationPolicy == .regular } ?? true,
                isFocusedApplication: ownerPID > 0 && ownerPID == frontmostPID
            )
        }
    }

    private func numericValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let int as Int: return Double(int)
        case let double as Double: return double
        case let float as Float: return Double(float)
        default: return nil
        }
    }
}

public struct SystemPowerState: Sendable, Equatable {
    public var isLowPowerModeEnabled: Bool
    public var isOnBattery: Bool
    public var isScreenLocked: Bool
    public var isDisplayAsleep: Bool

    public init(
        isLowPowerModeEnabled: Bool = false,
        isOnBattery: Bool = false,
        isScreenLocked: Bool = false,
        isDisplayAsleep: Bool = false
    ) {
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.isOnBattery = isOnBattery
        self.isScreenLocked = isScreenLocked
        self.isDisplayAsleep = isDisplayAsleep
    }
}

public protocol SystemPowerProvider: Sendable {
    func currentPowerState() -> SystemPowerState
}

private final class PowerNotificationObserverToken: @unchecked Sendable {
    private let observer: any NSObjectProtocol
    private let removal: () -> Void

    init(observer: any NSObjectProtocol, center: NotificationCenter) {
        self.observer = observer
        removal = { center.removeObserver(observer) }
    }

    init(observer: any NSObjectProtocol, distributedCenter: DistributedNotificationCenter) {
        self.observer = observer
        removal = { distributedCenter.removeObserver(observer) }
    }

    func remove() {
        removal()
    }
}

private final class MonitorTimerToken: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    init(timer: Timer) {
        self.timer = timer
    }

    func invalidate() {
        lock.lock()
        let timer = self.timer
        self.timer = nil
        lock.unlock()
        timer?.invalidate()
    }
}

/// Thread-safe power provider combining ProcessInfo low-power state, IOPS battery state, and
/// DistributedNotificationCenter lock/unlock events. There is no high-frequency polling here;
/// lock state is event-updated and power state is read only when the monitor evaluates.
public final class DefaultSystemPowerProvider: SystemPowerProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var screenLocked = false
    private var displaySleeping = false
    private var systemSleeping = false
    private var lastSleepEventTime: Date?
    private var observerTokens: [PowerNotificationObserverToken] = []

    public init() {
        screenLocked = Self.liveScreenLockedState() ?? false
        let distributedCenter = DistributedNotificationCenter.default()
        let lockedObserver = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setScreenLocked(true)
        }
        let unlockedObserver = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setScreenLocked(false)
            self?.setSleepState(displayAsleep: false, systemAsleep: false)
        }
        observerTokens = [
            PowerNotificationObserverToken(observer: lockedObserver, distributedCenter: distributedCenter),
            PowerNotificationObserverToken(observer: unlockedObserver, distributedCenter: distributedCenter),
        ]

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let sleepStates: [(Notification.Name, Bool?, Bool?)] = [
            (NSWorkspace.screensDidSleepNotification, true, nil),
            (NSWorkspace.screensDidWakeNotification, false, nil),
            (NSWorkspace.willSleepNotification, nil, true),
            (NSWorkspace.didWakeNotification, false, false),
        ]
        for (name, displayAsleep, systemAsleep) in sleepStates {
            let observer = workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setSleepState(displayAsleep: displayAsleep, systemAsleep: systemAsleep)
            }
            observerTokens.append(PowerNotificationObserverToken(observer: observer, center: workspaceCenter))
        }
    }

    deinit {
        for token in observerTokens { token.remove() }
    }

    public static func liveScreenLockedState() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return nil
        }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    public static func isMainDisplayAsleep() -> Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    public func currentPowerState() -> SystemPowerState {
        let liveLocked = Self.liveScreenLockedState()
        let liveDisplayAsleep = Self.isMainDisplayAsleep()
        let effectiveLocked: Bool
        let effectiveAsleep: Bool
        lock.lock()
        if let liveLocked {
            screenLocked = liveLocked
            effectiveLocked = liveLocked
        } else {
            effectiveLocked = screenLocked
        }
        if liveDisplayAsleep {
            effectiveAsleep = true
        } else {
            // Reconcile cached sleep notifications with live hardware state so a missed
            // screensDidWake/didWake notification can never leave wallpapers permanently paused.
            if (displaySleeping || systemSleeping),
               let lastSleep = lastSleepEventTime,
               Date().timeIntervalSince(lastSleep) > 3.0 {
                displaySleeping = false
                systemSleeping = false
                lastSleepEventTime = nil
            }
            effectiveAsleep = displaySleeping || systemSleeping
        }
        lock.unlock()
        return SystemPowerState(
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isOnBattery: Self.isRunningOnBattery(),
            isScreenLocked: effectiveLocked,
            isDisplayAsleep: effectiveAsleep
        )
    }

    public static func isRunningOnBattery() -> Bool {
        let powerSourcesInfo = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(powerSourcesInfo).takeRetainedValue() as [CFTypeRef]
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(powerSourcesInfo, source).takeUnretainedValue() as? [String: Any],
                  (description[kIOPSIsPresentKey] as? Bool) ?? true else {
                continue
            }
            if (description[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue {
                return true
            }
        }
        return false
    }

    private func setScreenLocked(_ locked: Bool) {
        lock.lock()
        screenLocked = locked
        lock.unlock()
    }

    func setSleepState(displayAsleep: Bool?, systemAsleep: Bool?, now: Date = Date()) {
        lock.lock()
        if let displayAsleep { displaySleeping = displayAsleep }
        if let systemAsleep { systemSleeping = systemAsleep }
        if displaySleeping || systemSleeping {
            lastSleepEventTime = now
        } else {
            lastSleepEventTime = nil
        }
        lock.unlock()
    }

    private func isScreenLocked() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return screenLocked
    }

    private func isDisplayAsleep() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return displaySleeping || systemSleeping
    }
}

public enum ApplicationWallpaperRule: String, Codable, Sendable, Equatable {
    case alwaysPause
    case alwaysIgnore
    case keepRunning
}

public struct OcclusionConfiguration: Sendable, Equatable {
    public var occlusionThreshold: Double
    public var fullscreenCoverageThreshold: Double
    public var fullscreenLayerThreshold: Int
    public var applicationRules: [String: ApplicationWallpaperRule]
    public var ignoredOwnerNames: Set<String>

    public static let defaultIgnoredOwnerNames: Set<String> = [
        "Window Server",
        "WindowManager",
        "Dock",
        "程序坞",
        "Control Center",
        "ControlCentre",
        "控制中心",
        "SystemUIServer",
        "Notification Center",
        "通知中心",
        "Wallpaper",
        "WallpaperAgent",
        "Kabe",
        "KabeApp",
        "kabe-cli",
    ]

    public static let defaultIgnoredBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.WindowManager",
        "com.apple.Spotlight",
        "com.apple.WallpaperAgent",
        "dev.blueberrycongee.kabe",
    ]

    public init(
        occlusionThreshold: Double = 0.95,
        fullscreenCoverageThreshold: Double = 0.98,
        fullscreenLayerThreshold: Int = Int(CGWindowLevelForKey(.mainMenuWindow)),
        applicationRules: [String: ApplicationWallpaperRule] = [:],
        ignoredOwnerNames: Set<String> = OcclusionConfiguration.defaultIgnoredOwnerNames
    ) {
        self.occlusionThreshold = min(1, max(0.01, occlusionThreshold))
        self.fullscreenCoverageThreshold = min(1, max(0.5, fullscreenCoverageThreshold))
        self.fullscreenLayerThreshold = fullscreenLayerThreshold
        var normalizedRules: [String: ApplicationWallpaperRule] = [:]
        for (key, value) in applicationRules {
            normalizedRules[key.lowercased()] = value
        }
        self.applicationRules = normalizedRules
        self.ignoredOwnerNames = ignoredOwnerNames
    }

    public func rule(for window: WindowSnapshot) -> ApplicationWallpaperRule? {
        if let bundleIdentifier = window.bundleIdentifier?.lowercased(),
           let rule = applicationRules[bundleIdentifier] {
            return rule
        }
        return applicationRules[window.ownerName.lowercased()]
    }
}

public struct DisplayOcclusionState: Sendable, Equatable {
    public var displayID: DisplayID
    public var coverageRatio: Double
    public var hasFullscreenApplication: Bool
    public var isOccluded: Bool
    public var hasFocusedApplication: Bool
    public var shouldPauseWallpaper: Bool
    public var alwaysPauseApplications: [String]
    public var keepRunningApplications: [String]
    public var contributingWindowCount: Int

    public init(
        displayID: DisplayID,
        coverageRatio: Double = 0,
        hasFullscreenApplication: Bool = false,
        isOccluded: Bool = false,
        hasFocusedApplication: Bool = false,
        shouldPauseWallpaper: Bool = false,
        alwaysPauseApplications: [String] = [],
        keepRunningApplications: [String] = [],
        contributingWindowCount: Int = 0
    ) {
        self.displayID = displayID
        self.coverageRatio = coverageRatio
        self.hasFullscreenApplication = hasFullscreenApplication
        self.isOccluded = isOccluded
        self.hasFocusedApplication = hasFocusedApplication
        self.shouldPauseWallpaper = shouldPauseWallpaper
        self.alwaysPauseApplications = alwaysPauseApplications
        self.keepRunningApplications = keepRunningApplications
        self.contributingWindowCount = contributingWindowCount
    }
}

/// Pure per-display geometry analyzer. Union area is computed exactly (rather than summing
/// overlapping intersections), which keeps coverage deterministic for overlapping windows.
public struct DisplayOcclusionAnalyzer: Sendable, Equatable {
    public var configuration: OcclusionConfiguration

    public init(configuration: OcclusionConfiguration = OcclusionConfiguration()) {
        self.configuration = configuration
    }

    public func analyze(displays: [DisplayDescriptor], windows: [WindowSnapshot]) -> [DisplayID: DisplayOcclusionState] {
        Dictionary(uniqueKeysWithValues: displays.map { display in
            (display.id, analyze(display: display, windows: windows))
        })
    }

    public func analyze(display: DisplayDescriptor, windows: [WindowSnapshot]) -> DisplayOcclusionState {
        let displayArea = Double(display.frame.width * display.frame.height)
        guard displayArea > 0 else {
            return DisplayOcclusionState(displayID: display.id)
        }

        var allIntersectingRects: [CGRect] = []
        var ordinaryWindowRects: [CGRect] = []
        var hasFullscreen = false
        var hasFocusedApplication = false
        var sawTopmostNormalWindow = false
        var alwaysPauseApplications = Set<String>()
        var keepRunningApplications = Set<String>()
        var contributingWindowCount = 0

        for window in windows where isEligible(window) {
            let intersection = window.bounds.intersection(display.frame)
            guard !intersection.isNull, intersection.width > 0.5, intersection.height > 0.5 else { continue }

            let identity = window.bundleIdentifier ?? window.ownerName
            if let rule = configuration.rule(for: window) {
                switch rule {
                case .alwaysPause:
                    alwaysPauseApplications.insert(identity)
                    continue
                case .alwaysIgnore:
                    continue
                case .keepRunning:
                    keepRunningApplications.insert(identity)
                    continue
                }
            }

            let isSubstantialNormalWindow = window.layer == 0
                && intersection.width >= 40 && intersection.height >= 40
                && !(window.bounds.width < 120 && window.bounds.height < 60)
            if isSubstantialNormalWindow {
                let isFirstNormalWindow = !sawTopmostNormalWindow
                sawTopmostNormalWindow = true
                if window.isFocusedApplication {
                    let isFinder = window.bundleIdentifier?.caseInsensitiveCompare("com.apple.finder") == .orderedSame
                        || window.ownerName.caseInsensitiveCompare("Finder") == .orderedSame
                    // Clicking the empty Desktop activates Finder without raising background Finder windows above other apps.
                    if !isFinder || isFirstNormalWindow {
                        hasFocusedApplication = true
                    }
                }
            }

            allIntersectingRects.append(intersection)
            let intersectionRatio = Double(intersection.width * intersection.height) / displayArea
            let isFullscreenLike = intersectionRatio >= configuration.fullscreenCoverageThreshold ||
                (window.layer >= configuration.fullscreenLayerThreshold && intersectionRatio >= 0.5)
            if isFullscreenLike {
                hasFullscreen = true
            } else {
                ordinaryWindowRects.append(intersection)
                contributingWindowCount += 1
            }
        }

        let coveredArea = Self.unionArea(of: allIntersectingRects)
        let ordinaryCoveredArea = Self.unionArea(of: ordinaryWindowRects)
        let coverageRatio = min(1, coveredArea / displayArea)
        let ordinaryCoverageRatio = min(1, ordinaryCoveredArea / displayArea)
        let isOccluded = ordinaryCoverageRatio >= configuration.occlusionThreshold
        let shouldPause = hasFullscreen || isOccluded || hasFocusedApplication || !alwaysPauseApplications.isEmpty
        return DisplayOcclusionState(
            displayID: display.id,
            coverageRatio: coverageRatio,
            hasFullscreenApplication: hasFullscreen,
            isOccluded: isOccluded,
            hasFocusedApplication: hasFocusedApplication,
            shouldPauseWallpaper: shouldPause,
            alwaysPauseApplications: alwaysPauseApplications.sorted(),
            keepRunningApplications: keepRunningApplications.sorted(),
            contributingWindowCount: contributingWindowCount
        )
    }

    private func isEligible(_ window: WindowSnapshot) -> Bool {
        guard window.isOnScreen,
              window.alpha > 0.01,
              window.bounds.width > 0,
              window.bounds.height > 0,
              window.layer >= 0,
              !configuration.ignoredOwnerNames.contains(where: { $0.caseInsensitiveCompare(window.ownerName) == .orderedSame }),
              !(window.bundleIdentifier.map { bid in
                  OcclusionConfiguration.defaultIgnoredBundleIdentifiers.contains(where: { $0.caseInsensitiveCompare(bid) == .orderedSame })
              } ?? false) else {
            return false
        }
        return true
    }

    static func unionArea(of rectangles: [CGRect]) -> Double {
        guard !rectangles.isEmpty else { return 0 }
        let xs = Array(Set(rectangles.flatMap { [$0.minX, $0.maxX] })).sorted()
        guard xs.count > 1 else { return 0 }
        var total = 0.0
        for index in 0..<(xs.count - 1) {
            let x1 = xs[index]
            let x2 = xs[index + 1]
            let width = x2 - x1
            guard width > 0 else { continue }
            let yIntervals: [(CGFloat, CGFloat)] = rectangles.compactMap { rect in
                guard rect.minX < x2, rect.maxX > x1 else { return nil }
                return (rect.minY, rect.maxY)
            }.sorted { lhs, rhs in
                lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
            }
            var yUnion = 0.0
            var currentStart: CGFloat?
            var currentEnd: CGFloat = 0
            for interval in yIntervals {
                guard interval.1 > interval.0 else { continue }
                if let start = currentStart {
                    if interval.0 <= currentEnd {
                        currentEnd = max(currentEnd, interval.1)
                    } else {
                        yUnion += Double(currentEnd - start)
                        currentStart = interval.0
                        currentEnd = interval.1
                    }
                } else {
                    currentStart = interval.0
                    currentEnd = interval.1
                }
            }
            if let start = currentStart {
                yUnion += Double(currentEnd - start)
            }
            total += Double(width) * yUnion
        }
        return total
    }
}

public struct DisplayPowerDecision: Sendable, Equatable {
    public var playbackState: PlaybackState
    public var effectiveFPS: Int
    public var shouldMuteAudio: Bool

    public init(playbackState: PlaybackState, effectiveFPS: Int, shouldMuteAudio: Bool) {
        self.playbackState = playbackState
        self.effectiveFPS = effectiveFPS
        self.shouldMuteAudio = shouldMuteAudio
    }

    public var isPlaying: Bool { playbackState == .playing }
}

public struct PowerEvaluationContext: Sendable, Equatable {
    public var occlusion: DisplayOcclusionState
    public var powerState: SystemPowerState
    public var policy: PowerPolicy
    public var isUserPaused: Bool
    public var isOtherAudioPlaying: Bool

    public init(
        occlusion: DisplayOcclusionState,
        powerState: SystemPowerState = SystemPowerState(),
        policy: PowerPolicy = .balanced,
        isUserPaused: Bool = false,
        isOtherAudioPlaying: Bool = false
    ) {
        self.occlusion = occlusion
        self.powerState = powerState
        self.policy = policy
        self.isUserPaused = isUserPaused
        self.isOtherAudioPlaying = isOtherAudioPlaying
    }
}

/// Deterministic pure decision matrix. `throttleFPS` uses `batteryFPS` as the configured
/// reduced rate because `PowerPolicy` intentionally exposes one low-power rate knob.
public enum PowerPolicyEvaluator {
    public static func evaluate(_ context: PowerEvaluationContext) -> DisplayPowerDecision {
        evaluate(
            occlusion: context.occlusion,
            powerState: context.powerState,
            policy: context.policy,
            isUserPaused: context.isUserPaused,
            isOtherAudioPlaying: context.isOtherAudioPlaying
        )
    }

    public static func evaluate(
        occlusion: DisplayOcclusionState,
        powerState: SystemPowerState = SystemPowerState(),
        policy: PowerPolicy = .balanced,
        isUserPaused: Bool = false,
        isOtherAudioPlaying: Bool = false
    ) -> DisplayPowerDecision {
        let targetFPS = max(0, policy.targetFPS)
        let throttledFPS = max(0, min(targetFPS, policy.batteryFPS))
        var state = PlaybackState.playing
        var wantsThrottle = false

        if isUserPaused {
            state = .pausedByUser
        } else if powerState.isScreenLocked || powerState.isDisplayAsleep {
            state = .pausedByLockScreen
        } else if occlusion.hasFullscreenApplication {
            switch policy.fullscreenAction {
            case .pause: state = .pausedByFullscreen
            case .throttleFPS: wantsThrottle = true
            case .keepRunning: break
            }
        }

        if state == .playing, !occlusion.alwaysPauseApplications.isEmpty || occlusion.isOccluded {
            switch policy.occludedDesktopAction {
            case .pause: state = .pausedByOcclusion
            case .throttleFPS: wantsThrottle = true
            case .keepRunning: break
            }
        }

        if state == .playing, occlusion.hasFocusedApplication {
            switch policy.focusedAppAction {
            case .pause: state = .pausedByFocusedApp
            case .throttleFPS: wantsThrottle = true
            case .keepRunning: break
            }
        }

        if state == .playing, powerState.isLowPowerModeEnabled {
            switch policy.lowPowerModeAction {
            case .pause: state = .pausedByBattery
            case .throttleFPS: wantsThrottle = true
            case .keepRunning: break
            }
        }

        if powerState.isOnBattery {
            wantsThrottle = true
        }

        var effectiveFPS = wantsThrottle ? throttledFPS : targetFPS
        if state == .playing, powerState.isOnBattery, effectiveFPS == 0 {
            state = .pausedByBattery
        }
        if state != .playing {
            effectiveFPS = 0
        }

        let shouldMute = state != .playing || (policy.muteWhenOtherAudioPlays && isOtherAudioPlaying)
        return DisplayPowerDecision(playbackState: state, effectiveFPS: effectiveFPS, shouldMuteAudio: shouldMute)
    }
}

/// Event-driven power/occlusion monitor. Expensive CGWindow/IOPS reads happen only for workspace
/// activation, power/lock events, display updates, or the low-frequency fallback timer.
@MainActor
public final class PowerAndOcclusionMonitor {
    public private(set) var displays: [DisplayDescriptor]
    public private(set) var latestOcclusionByDisplay: [DisplayID: DisplayOcclusionState] = [:]
    public private(set) var latestDecisions: [DisplayID: DisplayPowerDecision] = [:]

    public var policy: PowerPolicy
    public var isUserPaused = false
    public var isOtherAudioPlaying = false
    /// Optional live provider used by the coordinator to reflect system audio activity without polling at high frequency.
    public var otherAudioPlayingProvider: (@Sendable () -> Bool)?
    public var fallbackEvaluationInterval: TimeInterval
    public var eventEvaluationDebounceInterval: TimeInterval

    public var onDecisionsChanged: (@MainActor ([DisplayID: DisplayPowerDecision]) -> Void)?
    public var onOcclusionChanged: (@MainActor ([DisplayID: DisplayOcclusionState]) -> Void)?

    public let windowSnapshotProvider: any WindowSnapshotProvider
    private let systemPowerProvider: any SystemPowerProvider
    private let occlusionAnalyzer: DisplayOcclusionAnalyzer
    private var timerToken: MonitorTimerToken?
    private var eventEvaluationTimerToken: MonitorTimerToken?
    private var observerTokens: [PowerNotificationObserverToken] = []
    private var isMonitoring = false

    deinit {
        timerToken?.invalidate()
        eventEvaluationTimerToken?.invalidate()
        for token in observerTokens { token.remove() }
    }

    public init(
        displays: [DisplayDescriptor],
        windowSnapshotProvider: any WindowSnapshotProvider = CGWindowSnapshotProvider(),
        systemPowerProvider: any SystemPowerProvider = DefaultSystemPowerProvider(),
        occlusionAnalyzer: DisplayOcclusionAnalyzer = DisplayOcclusionAnalyzer(),
        policy: PowerPolicy = .balanced,
        fallbackEvaluationInterval: TimeInterval = 2.0,
        eventEvaluationDebounceInterval: TimeInterval = 0.1,
        startAutomatically: Bool = false
    ) {
        self.displays = displays
        self.windowSnapshotProvider = windowSnapshotProvider
        self.systemPowerProvider = systemPowerProvider
        self.occlusionAnalyzer = occlusionAnalyzer
        self.policy = policy
        self.fallbackEvaluationInterval = max(0.5, fallbackEvaluationInterval)
        self.eventEvaluationDebounceInterval = max(0, eventEvaluationDebounceInterval)
        evaluateNow()
        if startAutomatically {
            startMonitoring()
        }
    }

    public func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        let workspaceEventNames: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ]
        for name in workspaceEventNames {
            observeWorkspaceNotification(name, immediate: false)
        }

        let sleepEventNames: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
        ]
        for name in sleepEventNames {
            observeWorkspaceNotification(name, immediate: true)
        }

        let powerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleEventDrivenEvaluation()
            }
        }
        observerTokens.append(PowerNotificationObserverToken(observer: powerObserver, center: .default))

        let distributedCenter = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            let observer = distributedCenter.addObserver(
                forName: Notification.Name(name),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.evaluateImmediatelyFromEvent()
                }
            }
            observerTokens.append(PowerNotificationObserverToken(observer: observer, distributedCenter: distributedCenter))
        }

        let timer = Timer(timeInterval: fallbackEvaluationInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        timerToken = MonitorTimerToken(timer: timer)
    }

    public func stopMonitoring() {
        isMonitoring = false
        timerToken?.invalidate()
        timerToken = nil
        eventEvaluationTimerToken?.invalidate()
        eventEvaluationTimerToken = nil
        for token in observerTokens { token.remove() }
        observerTokens.removeAll()
    }

    private func observeWorkspaceNotification(_ name: Notification.Name, immediate: Bool) {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let observer = workspaceCenter.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if immediate {
                    self?.evaluateImmediatelyFromEvent()
                } else {
                    self?.scheduleEventDrivenEvaluation()
                }
            }
        }
        observerTokens.append(PowerNotificationObserverToken(observer: observer, center: workspaceCenter))
    }

    private func evaluateImmediatelyFromEvent() {
        guard isMonitoring else { return }
        eventEvaluationTimerToken?.invalidate()
        eventEvaluationTimerToken = nil
        evaluateNow()
        // Follow up briefly after sleep/wake/unlock notifications in case WindowServer or
        // display sleep state settles asynchronously on the next runloop turn.
        let followUp = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isMonitoring else { return }
                self.eventEvaluationTimerToken = nil
                self.evaluateNow()
            }
        }
        RunLoop.main.add(followUp, forMode: .common)
        eventEvaluationTimerToken = MonitorTimerToken(timer: followUp)
    }

    private func scheduleEventDrivenEvaluation() {
        guard isMonitoring, eventEvaluationTimerToken == nil else { return }
        guard eventEvaluationDebounceInterval > 0 else {
            evaluateNow()
            return
        }
        let timer = Timer(timeInterval: eventEvaluationDebounceInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.eventEvaluationTimerToken?.invalidate()
                self.eventEvaluationTimerToken = nil
                self.evaluateNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        eventEvaluationTimerToken = MonitorTimerToken(timer: timer)
    }

    public func teardown() {
        stopMonitoring()
    }

    public func updateDisplays(_ displays: [DisplayDescriptor]) {
        self.displays = displays.sorted { $0.id < $1.id }
        evaluateNow()
    }

    public func updatePolicy(_ policy: PowerPolicy) {
        self.policy = policy
        evaluateNow()
    }

    public func setUserPaused(_ paused: Bool) {
        guard isUserPaused != paused else { return }
        isUserPaused = paused
        evaluateNow()
    }

    public func setOtherAudioPlaying(_ playing: Bool) {
        guard isOtherAudioPlaying != playing else { return }
        isOtherAudioPlaying = playing
        evaluateNow()
    }

    /// Performs one deterministic evaluation pass. This method is public so tests and the
    /// coordinator can force evaluation after injecting a new snapshot provider/policy.
    public func evaluateNow() {
        let windows = windowSnapshotProvider.snapshotWindows()
        let powerState = systemPowerProvider.currentPowerState()
        let occlusions = occlusionAnalyzer.analyze(displays: displays, windows: windows)
        let otherAudioPlaying = otherAudioPlayingProvider?() ?? isOtherAudioPlaying
        var decisions: [DisplayID: DisplayPowerDecision] = [:]

        for display in displays {
            let occlusion = occlusions[display.id] ?? DisplayOcclusionState(displayID: display.id)
            decisions[display.id] = PowerPolicyEvaluator.evaluate(
                occlusion: occlusion,
                powerState: powerState,
                policy: policy,
                isUserPaused: isUserPaused,
                isOtherAudioPlaying: otherAudioPlaying
            )
        }

        let occlusionChanged = occlusions != latestOcclusionByDisplay
        latestOcclusionByDisplay = occlusions
        if occlusionChanged {
            onOcclusionChanged?(occlusions)
        }

        guard decisions != latestDecisions else { return }
        latestDecisions = decisions
        onDecisionsChanged?(decisions)
    }
}
