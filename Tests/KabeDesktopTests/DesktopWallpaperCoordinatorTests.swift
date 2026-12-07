import XCTest
import AppKit
import KabeCore
@testable import KabeDesktop

@MainActor
final class DesktopWallpaperCoordinatorTests: XCTestCase {
    func testCoordinatorAppliesIndependentPowerDecisionsAndHotSwapsRenderers() throws {
        let displayA = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let displayB = TestFixtures.display(id: 2, x: 100, width: 100, height: 100)
        let windowsProvider = MutableWindowSnapshotProvider()
        let powerProvider = MutableSystemPowerProvider()
        let windowManager = DesktopWindowManager(displays: [displayA, displayB], observesScreenParameterChanges: false)
        let monitor = PowerAndOcclusionMonitor(
            displays: [displayA, displayB],
            windowSnapshotProvider: windowsProvider,
            systemPowerProvider: powerProvider,
            fallbackEvaluationInterval: 60
        )
        let tracker = GlobalInputTracker(displays: [displayA, displayB])
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: windowManager,
            powerMonitor: monitor,
            inputTracker: tracker,
            configStore: nil
        )
        defer { coordinator.teardown() }

        let rendererA = MockDesktopSurfaceRenderer()
        let rendererB = MockDesktopSurfaceRenderer()
        coordinator.install(renderer: rendererA, displayID: displayA.id, wallpaperID: "wallpaper-a")
        coordinator.install(renderer: rendererB, displayID: displayB.id, wallpaperID: "wallpaper-b")

        XCTAssertEqual(rendererA.pausedHistory, [false])
        XCTAssertEqual(rendererB.pausedHistory, [false])
        XCTAssertTrue(windowManager.window(for: displayA.id)?.contentView === rendererA.view)

        windowsProvider.windows = [TestFixtures.window(owner: "Game", bounds: displayA.frame)]
        monitor.evaluateNow()
        XCTAssertEqual(rendererA.pausedHistory.last, true)
        XCTAssertEqual(rendererA.fpsHistory.last, 0)
        XCTAssertEqual(rendererA.mutedHistory.last, true)
        XCTAssertEqual(rendererB.pausedHistory.last, false)
        XCTAssertEqual(rendererB.fpsHistory.last, 60)

        windowsProvider.windows = []
        monitor.evaluateNow()
        XCTAssertEqual(rendererA.pausedHistory.last, false)
        XCTAssertEqual(rendererA.fpsHistory.last, 60)

        let replacement = MockDesktopSurfaceRenderer()
        coordinator.install(renderer: replacement, displayID: displayA.id, wallpaperID: "wallpaper-a2")
        XCTAssertTrue(rendererA.didTeardown)
        XCTAssertTrue(windowManager.window(for: displayA.id)?.contentView === replacement.view)
        XCTAssertFalse(replacement.didTeardown)
    }

    func testCoordinatorUserPauseMuteInputAndProperties() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let windowsProvider = MutableWindowSnapshotProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: windowsProvider,
            systemPowerProvider: MutableSystemPowerProvider(),
            fallbackEvaluationInterval: 60
        )
        let windowManager = DesktopWindowManager(displays: [display], observesScreenParameterChanges: false)
        let tracker = GlobalInputTracker(displays: [display])
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: windowManager,
            powerMonitor: monitor,
            inputTracker: tracker,
            configStore: nil
        )
        defer { coordinator.teardown() }
        let renderer = MockDesktopSurfaceRenderer()
        coordinator.install(renderer: renderer, displayID: display.id, wallpaperID: "wallpaper")

        coordinator.setUserPaused(true)
        XCTAssertEqual(renderer.pausedHistory.last, true)
        coordinator.setUserPaused(false)
        XCTAssertEqual(renderer.pausedHistory.last, false)

        monitor.setOtherAudioPlaying(true)
        XCTAssertEqual(renderer.mutedHistory.last, true)
        coordinator.setUserMuted(true)
        monitor.setOtherAudioPlaying(false)
        XCTAssertEqual(renderer.mutedHistory.last, true)
        coordinator.setUserMuted(false)
        XCTAssertEqual(renderer.mutedHistory.last, false)

        tracker.processEvent(globalPoint: CGPoint(x: 50, y: 25), kind: .leftMouseDown)
        XCTAssertEqual(renderer.pointerEvents.last?.normalized, CGPoint(x: 0.5, y: 0.25))
        XCTAssertEqual(renderer.pointerEvents.last?.leftDown, true)
        tracker.processEvent(globalPoint: CGPoint(x: 50, y: 25), kind: .leftMouseUp)
        XCTAssertEqual(renderer.pointerEvents.last?.leftDown, false)

        // When a regular app window covers part of the display, clicks inside it do not press the wallpaper,
        // while coordinate movement is still forwarded.
        windowsProvider.windows = [TestFixtures.window(owner: "Xcode", bounds: CGRect(x: 60, y: 0, width: 40, height: 100))]
        tracker.processEvent(globalPoint: CGPoint(x: 80, y: 50), kind: .leftMouseDown)
        XCTAssertEqual(renderer.pointerEvents.last?.normalized, CGPoint(x: 0.8, y: 0.5))
        XCTAssertEqual(renderer.pointerEvents.last?.leftDown, false)

        coordinator.updateUserProperties(["speed": .number(2)], for: display.id)
        XCTAssertEqual(renderer.propertyUpdates.last?["speed"], .number(2))
    }

    func testCoordinatorPersistsActiveWallpaperAndUnloadsCleanly() throws {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let configURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("config.json")
        let store = try KabeConfigStore(fileURL: configURL, createIfMissing: true)
        defer { try? FileManager.default.removeItem(at: configURL.deletingLastPathComponent()) }

        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: MutableWindowSnapshotProvider(),
            systemPowerProvider: MutableSystemPowerProvider(),
            fallbackEvaluationInterval: 60
        )
        let windowManager = DesktopWindowManager(displays: [display], observesScreenParameterChanges: false)
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: windowManager,
            powerMonitor: monitor,
            inputTracker: GlobalInputTracker(displays: [display]),
            configStore: store
        )
        defer { coordinator.teardown() }

        let renderer = MockDesktopSurfaceRenderer()
        coordinator.install(renderer: renderer, displayID: display.id, wallpaperID: "persisted", persist: true)
        XCTAssertEqual(store.configuration.activeWallpaper(forDisplay: display.id.description)?.wallpaperID, "persisted")

        coordinator.unloadWallpaper(for: display.id, persist: true)
        XCTAssertTrue(renderer.didTeardown)
        XCTAssertNil(store.configuration.activeWallpaper(forDisplay: display.id.description))
        XCTAssertNil(coordinator.renderer(for: display.id))
    }
    func testConfiguredWallpaperRestoresUsingPersistedDirectory() async throws {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let wallpaperDirectory = root.appendingPathComponent("wallpaper")
        try FileManager.default.createDirectory(at: wallpaperDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let project = WallpaperProject(title: "Restored", type: .web, file: "index.html", workshopID: "restored-id")
        try JSONEncoder().encode(project).write(to: wallpaperDirectory.appendingPathComponent("project.json"))
        let store = try KabeConfigStore(fileURL: root.appendingPathComponent("config.json"), createIfMissing: true)
        let provider = FakeDesktopRendererProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: MutableWindowSnapshotProvider(),
            systemPowerProvider: MutableSystemPowerProvider(),
            fallbackEvaluationInterval: 60
        )
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: DesktopWindowManager(displays: [display], observesScreenParameterChanges: false),
            powerMonitor: monitor,
            inputTracker: GlobalInputTracker(displays: [display]),
            configStore: store,
            rendererProvider: provider
        )
        defer { coordinator.teardown() }

        _ = try await coordinator.loadWallpaper(from: wallpaperDirectory, for: display.id, persist: true)
        XCTAssertEqual(provider.renderers.count, 1)
        XCTAssertEqual(
            store.configuration.activeWallpaper(forDisplay: display.id.description)?.directoryURL?.standardizedFileURL,
            wallpaperDirectory.standardizedFileURL
        )

        coordinator.unloadWallpaper(for: display.id, persist: false)
        try await coordinator.restoreConfiguredWallpapers()
        XCTAssertEqual(provider.renderers.count, 2)
        XCTAssertNotNil(coordinator.renderer(for: display.id))
    }

    func testDisplaySleepAndWakePauseAndResumeRendererImmediately() async {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let powerProvider = MutableSystemPowerProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: MutableWindowSnapshotProvider(),
            systemPowerProvider: powerProvider,
            fallbackEvaluationInterval: 60,
            startAutomatically: false
        )
        let tracker = GlobalInputTracker(
            displays: [display],
            monitorInstaller: { _, _ in NSObject() },
            monitorRemover: { _ in }
        )
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: DesktopWindowManager(displays: [display], observesScreenParameterChanges: false),
            powerMonitor: monitor,
            inputTracker: tracker,
            configStore: nil
        )
        defer { coordinator.teardown() }
        let renderer = MockDesktopSurfaceRenderer()
        coordinator.install(renderer: renderer, displayID: display.id, wallpaperID: "wallpaper")
        coordinator.start()
        XCTAssertEqual(renderer.pausedHistory.last, false)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        powerProvider.state = SystemPowerState(isDisplayAsleep: true)
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        var transitioned = false
        for _ in 0..<100 {
            if renderer.pausedHistory.last == true {
                transitioned = true
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(transitioned, "display sleep must reach the renderer without fallback polling")
        XCTAssertEqual(renderer.fpsHistory.last, 0)

        powerProvider.state = SystemPowerState()
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        transitioned = false
        for _ in 0..<100 {
            if renderer.pausedHistory.last == false {
                transitioned = true
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(transitioned, "display wake must resume the renderer without fallback polling")
    }

    func testInputAndAudioStopWhenAllDisplaysPauseAndResumeWhenOnePlays() {
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let windowsProvider = MutableWindowSnapshotProvider()
        let monitor = PowerAndOcclusionMonitor(
            displays: [display],
            windowSnapshotProvider: windowsProvider,
            systemPowerProvider: MutableSystemPowerProvider(),
            fallbackEvaluationInterval: 60
        )
        var installCount = 0
        var removeCount = 0
        let tracker = GlobalInputTracker(
            displays: [display],
            windowSnapshotProvider: windowsProvider,
            monitorInstaller: { _, _ in
                installCount += 1
                return NSObject()
            },
            monitorRemover: { _ in
                removeCount += 1
            }
        )
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: DesktopWindowManager(displays: [display], observesScreenParameterChanges: false),
            powerMonitor: monitor,
            inputTracker: tracker,
            configStore: nil
        )
        defer { coordinator.teardown() }
        let renderer = MockDesktopSurfaceRenderer()
        coordinator.install(renderer: renderer, displayID: display.id, wallpaperID: "wallpaper")

        coordinator.start()
        XCTAssertTrue(tracker.isTracking)
        XCTAssertFalse(tracker.isPaused)
        XCTAssertEqual(installCount, 1)
        XCTAssertTrue(coordinator.isAudioForwardingActive)

        windowsProvider.windows = [TestFixtures.window(owner: "Game", bounds: display.frame)]
        monitor.evaluateNow()
        XCTAssertEqual(renderer.pausedHistory.last, true)
        XCTAssertTrue(tracker.isPaused)
        XCTAssertFalse(tracker.isTracking)
        XCTAssertEqual(removeCount, 1)
        XCTAssertFalse(coordinator.isAudioForwardingActive)

        windowsProvider.windows = []
        monitor.evaluateNow()
        XCTAssertEqual(renderer.pausedHistory.last, false)
        XCTAssertFalse(tracker.isPaused)
        XCTAssertTrue(tracker.isTracking)
        XCTAssertEqual(installCount, 2)
        XCTAssertTrue(coordinator.isAudioForwardingActive)

        let silentRenderer = MockDesktopSurfaceRenderer()
        coordinator.install(
            renderer: silentRenderer,
            project: WallpaperProject(title: "Silent", type: .scene, file: "scene.json"),
            displayID: display.id,
            wallpaperID: "silent"
        )
        XCTAssertTrue(tracker.isTracking, "visual playback must keep pointer tracking active")
        XCTAssertFalse(coordinator.isAudioForwardingActive, "non-audio-reactive wallpaper must not keep the audio timer alive")
        coordinator.forwardAudioSpectrumNow()
        XCTAssertTrue(silentRenderer.spectra.isEmpty)
    }
}

@MainActor
final class MockDesktopSurfaceRenderer: DesktopSurfaceRenderer {
    let view = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    var pausedHistory: [Bool] = []
    var fpsHistory: [Int] = []
    var mutedHistory: [Bool] = []
    var propertyUpdates: [[String: UserPropertyValue]] = []
    var pointerEvents: [(normalized: CGPoint, leftDown: Bool)] = []
    var spectra: [AudioSpectrumSnapshot] = []
    var didTeardown = false

    func setPaused(_ paused: Bool) { pausedHistory.append(paused) }
    func setTargetFPS(_ fps: Int) { fpsHistory.append(fps) }
    func updateUserProperties(_ properties: [String: UserPropertyValue]) { propertyUpdates.append(properties) }
    func updatePointer(normalized: CGPoint, leftDown: Bool) { pointerEvents.append((normalized, leftDown)) }
    func updateAudioSpectrum(_ spectrum: AudioSpectrumSnapshot) { spectra.append(spectrum) }
    func setMuted(_ muted: Bool) { mutedHistory.append(muted) }
    func teardown() { didTeardown = true }
}


@MainActor
final class FakeDesktopRendererProvider: DesktopWallpaperRendererProviding {
    private(set) var renderers: [MockDesktopSurfaceRenderer] = []

    func makeRenderer(
        project: WallpaperProject,
        display: DisplayDescriptor,
        resourceProvider: WallpaperResourceProvider
    ) throws -> any DesktopSurfaceRenderer {
        let renderer = MockDesktopSurfaceRenderer()
        renderers.append(renderer)
        return renderer
    }
}
