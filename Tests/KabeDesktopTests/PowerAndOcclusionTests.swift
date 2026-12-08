import XCTest
import AppKit
import KabeCore
@testable import KabeDesktop

final class DisplayOcclusionAnalyzerTests: XCTestCase {
    func testFullscreenOnDisplayADoesNotAffectIndependentDisplayB() {
        let displayA = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let displayB = TestFixtures.display(id: 2, x: 100, width: 100, height: 100)
        let windows = [
            TestFixtures.window(owner: "Game", bundleID: "com.example.game", bounds: displayA.frame)
        ]
        let analyzer = DisplayOcclusionAnalyzer()
        let states = analyzer.analyze(displays: [displayA, displayB], windows: windows)

        XCTAssertTrue(states[displayA.id]?.hasFullscreenApplication ?? false)
        XCTAssertTrue(states[displayA.id]?.shouldPauseWallpaper ?? false)
        XCTAssertEqual(states[displayA.id]?.coverageRatio ?? 0, 1, accuracy: 0.0001)
        XCTAssertFalse(states[displayB.id]?.hasFullscreenApplication ?? true)
        XCTAssertFalse(states[displayB.id]?.shouldPauseWallpaper ?? true)
        XCTAssertEqual(states[displayB.id]?.coverageRatio ?? 1, 0, accuracy: 0.0001)
    }

    func testCoverageUsesExactUnionOfOverlappingWindows() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let windows = [
            TestFixtures.window(owner: "A", bounds: CGRect(x: 0, y: 0, width: 50, height: 100)),
            TestFixtures.window(owner: "B", bounds: CGRect(x: 25, y: 0, width: 50, height: 100)),
        ]
        let state = DisplayOcclusionAnalyzer().analyze(display: display, windows: windows)
        XCTAssertEqual(state.coverageRatio, 0.75, accuracy: 0.0001)
    }

    func testOcclusionThresholdAndSmallWindow() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let occluding = [TestFixtures.window(owner: "Editor", bounds: CGRect(x: 0, y: 0, width: 96, height: 100))]
        XCTAssertTrue(DisplayOcclusionAnalyzer().analyze(display: display, windows: occluding).isOccluded)

        let small = [TestFixtures.window(owner: "Editor", bounds: CGRect(x: 0, y: 0, width: 94, height: 100))]
        XCTAssertFalse(DisplayOcclusionAnalyzer().analyze(display: display, windows: small).isOccluded)
    }

    func testApplicationRulesAlwaysPauseAlwaysIgnoreAndKeepRunning() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let configuration = OcclusionConfiguration(applicationRules: [
            "com.example.pause": .alwaysPause,
            "com.example.ignore": .alwaysIgnore,
            "com.example.keep": .keepRunning,
        ])
        let analyzer = DisplayOcclusionAnalyzer(configuration: configuration)

        let pauseState = analyzer.analyze(display: display, windows: [
            TestFixtures.window(owner: "Pause", bundleID: "com.example.pause", bounds: CGRect(x: 0, y: 0, width: 5, height: 5))
        ])
        XCTAssertTrue(pauseState.shouldPauseWallpaper)
        XCTAssertEqual(pauseState.alwaysPauseApplications, ["com.example.pause"])

        let ignoreState = analyzer.analyze(display: display, windows: [
            TestFixtures.window(owner: "Ignore", bundleID: "com.example.ignore", bounds: display.frame)
        ])
        XCTAssertFalse(ignoreState.shouldPauseWallpaper)
        XCTAssertEqual(ignoreState.coverageRatio, 0, accuracy: 0.0001)

        let keepState = analyzer.analyze(display: display, windows: [
            TestFixtures.window(owner: "Keep", bundleID: "com.example.keep", bounds: display.frame)
        ])
        XCTAssertFalse(keepState.shouldPauseWallpaper)
        XCTAssertEqual(keepState.keepRunningApplications, ["com.example.keep"])
    }

    func testFullscreenGeometryDoesNotCountAsOrdinaryWindowOcclusion() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let state = DisplayOcclusionAnalyzer().analyze(display: display, windows: [
            TestFixtures.window(owner: "Game", bounds: display.frame)
        ])
        XCTAssertTrue(state.hasFullscreenApplication)
        XCTAssertFalse(state.isOccluded)
        XCTAssertEqual(state.coverageRatio, 1, accuracy: 0.0001)
    }

    func testHighLayerWindowCoveringDisplayCountsAsFullscreen() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let state = DisplayOcclusionAnalyzer().analyze(display: display, windows: [
            TestFixtures.window(owner: "FullScreenApp", bounds: display.frame, layer: 24)
        ])
        XCTAssertTrue(state.hasFullscreenApplication)
    }
}

final class PowerPolicyEvaluatorTests: XCTestCase {
    private func occlusion(displayID: DisplayID = DisplayID(1), fullscreen: Bool = false, occluded: Bool = false, alwaysPause: [String] = []) -> DisplayOcclusionState {
        DisplayOcclusionState(
            displayID: displayID,
            coverageRatio: occluded ? 0.96 : 0,
            hasFullscreenApplication: fullscreen,
            isOccluded: occluded,
            shouldPauseWallpaper: fullscreen || occluded || !alwaysPause.isEmpty,
            alwaysPauseApplications: alwaysPause
        )
    }

    func testNormalBatteryAndLowPowerDecisionMatrix() {
        var policy = PowerPolicy.balanced
        policy.targetFPS = 60
        policy.batteryFPS = 30

        let normal = PowerPolicyEvaluator.evaluate(occlusion: occlusion(), policy: policy)
        XCTAssertEqual(normal.playbackState, .playing)
        XCTAssertEqual(normal.effectiveFPS, 60)
        XCTAssertFalse(normal.shouldMuteAudio)

        let battery = PowerPolicyEvaluator.evaluate(
            occlusion: occlusion(),
            powerState: SystemPowerState(isOnBattery: true),
            policy: policy
        )
        XCTAssertEqual(battery.playbackState, .playing)
        XCTAssertEqual(battery.effectiveFPS, 30)

        let lowPower = PowerPolicyEvaluator.evaluate(
            occlusion: occlusion(),
            powerState: SystemPowerState(isLowPowerModeEnabled: true),
            policy: policy
        )
        XCTAssertEqual(lowPower.playbackState, .pausedByBattery)
        XCTAssertEqual(lowPower.effectiveFPS, 0)
        XCTAssertTrue(lowPower.shouldMuteAudio)
    }

    func testLockScreenFullscreenOcclusionAndUserPausePriorities() {
        let policy = PowerPolicy.balanced
        XCTAssertEqual(
            PowerPolicyEvaluator.evaluate(occlusion: occlusion(), powerState: SystemPowerState(isScreenLocked: true), policy: policy).playbackState,
            .pausedByLockScreen
        )
        XCTAssertEqual(
            PowerPolicyEvaluator.evaluate(occlusion: occlusion(fullscreen: true), policy: policy).playbackState,
            .pausedByFullscreen
        )
        XCTAssertEqual(
            PowerPolicyEvaluator.evaluate(occlusion: occlusion(occluded: true), policy: policy).playbackState,
            .pausedByOcclusion
        )
        XCTAssertEqual(
            PowerPolicyEvaluator.evaluate(occlusion: occlusion(), policy: policy, isUserPaused: true).playbackState,
            .pausedByUser
        )
    }

    func testDisplaySleepPausesImmediatelyWithZeroFPS() {
        let decision = PowerPolicyEvaluator.evaluate(
            occlusion: occlusion(),
            powerState: SystemPowerState(isDisplayAsleep: true),
            policy: .balanced
        )
        XCTAssertEqual(decision.playbackState, .pausedByLockScreen)
        XCTAssertEqual(decision.effectiveFPS, 0)
        XCTAssertTrue(decision.shouldMuteAudio)
    }

    func testThrottleAndKeepRunningPolicies() {
        var policy = PowerPolicy.balanced
        policy.targetFPS = 60
        policy.batteryFPS = 30
        policy.fullscreenAction = .throttleFPS
        let throttled = PowerPolicyEvaluator.evaluate(occlusion: occlusion(fullscreen: true), policy: policy)
        XCTAssertEqual(throttled.playbackState, .playing)
        XCTAssertEqual(throttled.effectiveFPS, 30)

        policy.fullscreenAction = .keepRunning
        let running = PowerPolicyEvaluator.evaluate(occlusion: occlusion(fullscreen: true), policy: policy)
        XCTAssertEqual(running.playbackState, .playing)
        XCTAssertEqual(running.effectiveFPS, 60)
    }

    func testOtherAudioMuteMatrix() {
        var policy = PowerPolicy.balanced
        policy.muteWhenOtherAudioPlays = true
        let muted = PowerPolicyEvaluator.evaluate(occlusion: occlusion(), policy: policy, isOtherAudioPlaying: true)
        XCTAssertEqual(muted.playbackState, .playing)
        XCTAssertTrue(muted.shouldMuteAudio)

        policy.muteWhenOtherAudioPlays = false
        let unmuted = PowerPolicyEvaluator.evaluate(occlusion: occlusion(), policy: policy, isOtherAudioPlaying: true)
        XCTAssertFalse(unmuted.shouldMuteAudio)
    }

    func testFocusedAppPausesWallpaperAndRespectsFinderDesktopRule() {
        let display = TestFixtures.display(id: 1, x: 0, width: 1440, height: 900)
        let analyzer = DisplayOcclusionAnalyzer()

        // Non-fullscreen focused foreground app (only ~25% screen coverage) pauses wallpaper by default.
        let focusedEditor = WindowSnapshot(
            ownerName: "iTerm2",
            bundleIdentifier: "com.googlecode.iterm2",
            ownerPID: 500,
            bounds: CGRect(x: 200, y: 150, width: 700, height: 450),
            isFocusedApplication: true
        )
        let editorState = analyzer.analyze(display: display, windows: [focusedEditor])
        XCTAssertFalse(editorState.hasFullscreenApplication)
        XCTAssertFalse(editorState.isOccluded)
        XCTAssertTrue(editorState.hasFocusedApplication)

        let paused = PowerPolicyEvaluator.evaluate(occlusion: editorState, policy: .balanced)
        XCTAssertEqual(paused.playbackState, .pausedByFocusedApp)
        XCTAssertEqual(paused.effectiveFPS, 0)

        var throttlePolicy = PowerPolicy.balanced
        throttlePolicy.focusedAppAction = .throttleFPS
        let throttled = PowerPolicyEvaluator.evaluate(occlusion: editorState, policy: throttlePolicy)
        XCTAssertEqual(throttled.playbackState, .playing)
        XCTAssertEqual(throttled.effectiveFPS, throttlePolicy.batteryFPS)

        var keepRunningPolicy = PowerPolicy.balanced
        keepRunningPolicy.focusedAppAction = .keepRunning
        let running = PowerPolicyEvaluator.evaluate(occlusion: editorState, policy: keepRunningPolicy)
        XCTAssertEqual(running.playbackState, .playing)
        XCTAssertEqual(running.effectiveFPS, keepRunningPolicy.targetFPS)

        // Clicking empty Desktop activates Finder without raising a background Finder window above Chrome -> must keep playing.
        let chromeInFront = WindowSnapshot(
            ownerName: "Google Chrome",
            bundleIdentifier: "com.google.Chrome",
            ownerPID: 600,
            bounds: CGRect(x: 100, y: 100, width: 600, height: 400),
            isFocusedApplication: false
        )
        let finderBehind = WindowSnapshot(
            ownerName: "Finder",
            bundleIdentifier: "com.apple.finder",
            ownerPID: 700,
            bounds: CGRect(x: 150, y: 150, width: 600, height: 400),
            isFocusedApplication: true
        )
        let desktopClickedState = analyzer.analyze(display: display, windows: [chromeInFront, finderBehind])
        XCTAssertFalse(desktopClickedState.hasFocusedApplication)
        XCTAssertEqual(PowerPolicyEvaluator.evaluate(occlusion: desktopClickedState, policy: .balanced).playbackState, .playing)

        // Raising Finder window to topmost DOES count as a focused foreground app.
        let finderFocusedState = analyzer.analyze(display: display, windows: [finderBehind, chromeInFront])
        XCTAssertTrue(finderFocusedState.hasFocusedApplication)
        XCTAssertEqual(PowerPolicyEvaluator.evaluate(occlusion: finderFocusedState, policy: .balanced).playbackState, .pausedByFocusedApp)
    }
}

@MainActor
final class PowerAndOcclusionMonitorTests: XCTestCase {
    func testMonitorProducesIndependentPerDisplayDecisionsAndCallbacksOnlyOnChange() {
        let displayA = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let displayB = TestFixtures.display(id: 2, x: 100, width: 100, height: 100)
        let windowsProvider = MutableWindowSnapshotProvider()
        let powerProvider = MutableSystemPowerProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [displayA, displayB],
            windowSnapshotProvider: windowsProvider,
            systemPowerProvider: powerProvider,
            fallbackEvaluationInterval: 60
        )
        defer { monitor.teardown() }

        var callbackCount = 0
        var latest: [DisplayID: DisplayPowerDecision] = [:]
        monitor.onDecisionsChanged = { decisions in
            callbackCount += 1
            latest = decisions
        }

        windowsProvider.windows = [TestFixtures.window(owner: "Game", bounds: displayA.frame)]
        monitor.evaluateNow()
        XCTAssertEqual(callbackCount, 1)
        XCTAssertEqual(latest[displayA.id]?.playbackState, .pausedByFullscreen)
        XCTAssertEqual(latest[displayB.id]?.playbackState, .playing)

        monitor.evaluateNow()
        XCTAssertEqual(callbackCount, 1, "unchanged decisions must not re-notify")

        powerProvider.state = SystemPowerState(isScreenLocked: true)
        monitor.evaluateNow()
        XCTAssertEqual(callbackCount, 2)
        XCTAssertEqual(latest[displayB.id]?.playbackState, .pausedByLockScreen)
    }

    func testDisplaySleepAndWakeNotificationsPauseAndResumeImmediately() async {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let powerProvider = MutableSystemPowerProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: MutableWindowSnapshotProvider(),
            systemPowerProvider: powerProvider,
            fallbackEvaluationInterval: 60,
            startAutomatically: true
        )
        defer { monitor.teardown() }
        XCTAssertEqual(monitor.latestDecisions[display.id]?.playbackState, .playing)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        powerProvider.state = SystemPowerState(isDisplayAsleep: true)
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        let paused = await waitForMainActorCondition {
            monitor.latestDecisions[display.id]?.playbackState == .pausedByLockScreen
        }
        XCTAssertTrue(paused, "display sleep notification must pause without waiting for fallback polling")
        XCTAssertEqual(monitor.latestDecisions[display.id]?.effectiveFPS, 0)

        powerProvider.state = SystemPowerState()
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        let resumed = await waitForMainActorCondition {
            monitor.latestDecisions[display.id]?.playbackState == .playing
        }
        XCTAssertTrue(resumed, "display wake notification must resume without waiting for fallback polling")
    }

    func testDefaultPowerProviderTracksDisplayAndSystemSleepNotifications() {
        let provider = DefaultSystemPowerProvider()
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        XCTAssertFalse(provider.currentPowerState().isDisplayAsleep)

        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        XCTAssertTrue(provider.currentPowerState().isDisplayAsleep)
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        XCTAssertFalse(provider.currentPowerState().isDisplayAsleep)

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        XCTAssertTrue(provider.currentPowerState().isDisplayAsleep)
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        XCTAssertTrue(provider.currentPowerState().isDisplayAsleep, "screen wake must not clear an active system-sleep state")
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        XCTAssertFalse(provider.currentPowerState().isDisplayAsleep)

        // System wake without a matching screensDidWakeNotification must clear stale display sleep.
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        XCTAssertTrue(provider.currentPowerState().isDisplayAsleep)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        XCTAssertFalse(provider.currentPowerState().isDisplayAsleep, "didWake must clear stale display-sleep state")

        // Even if macOS drops wake notifications entirely, stale sleep flags older than the transition
        // window reconcile against live CGDisplayIsAsleep so wallpapers never stay frozen permanently.
        provider.setSleepState(displayAsleep: true, systemAsleep: true, now: Date().addingTimeInterval(-10))
        if !DefaultSystemPowerProvider.isMainDisplayAsleep() {
            XCTAssertFalse(provider.currentPowerState().isDisplayAsleep)
        }
    }

    func testWorkspaceEvaluationBurstsAreDebounced() async {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let windowsProvider = MutableWindowSnapshotProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: windowsProvider,
            systemPowerProvider: MutableSystemPowerProvider(),
            fallbackEvaluationInterval: 60,
            eventEvaluationDebounceInterval: 0.05,
            startAutomatically: true
        )
        defer { monitor.teardown() }
        let baselineSnapshots = windowsProvider.snapshotCount
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for _ in 0..<8 {
            workspaceCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared)
            workspaceCenter.post(name: NSWorkspace.didHideApplicationNotification, object: NSWorkspace.shared)
            workspaceCenter.post(name: NSWorkspace.didUnhideApplicationNotification, object: NSWorkspace.shared)
        }

        let evaluated = await waitForMainActorCondition {
            windowsProvider.snapshotCount > baselineSnapshots
        }
        XCTAssertTrue(evaluated)
        XCTAssertEqual(windowsProvider.snapshotCount, baselineSnapshots + 1, "workspace notification bursts must coalesce into one CGWindow snapshot")
    }
}

@MainActor
private func waitForMainActorCondition(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

final class MutableWindowSnapshotProvider: WindowSnapshotProvider, @unchecked Sendable {
    var windows: [WindowSnapshot] = []
    var snapshotCount = 0
    func snapshotWindows() -> [WindowSnapshot] {
        snapshotCount += 1
        return windows
    }
}

final class MutableSystemPowerProvider: SystemPowerProvider, @unchecked Sendable {
    var state = SystemPowerState()
    func currentPowerState() -> SystemPowerState { state }
}
