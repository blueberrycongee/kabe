import XCTest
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
}

final class MutableWindowSnapshotProvider: WindowSnapshotProvider, @unchecked Sendable {
    var windows: [WindowSnapshot] = []
    func snapshotWindows() -> [WindowSnapshot] { windows }
}

final class MutableSystemPowerProvider: SystemPowerProvider, @unchecked Sendable {
    var state = SystemPowerState()
    func currentPowerState() -> SystemPowerState { state }
}
