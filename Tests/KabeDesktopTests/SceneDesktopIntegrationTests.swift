import AppKit
import KabeCore
import MetalKit
import XCTest
@testable import KabeDesktop

@MainActor
final class SceneDesktopIntegrationTests: XCTestCase {
    func testDefaultSceneSurfaceRendersUpdatesSleepsAndTearsDown() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device required") }
        _ = NSApplication.shared
        let display = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let snapshots = MutableWindowSnapshotProvider()
        let manager = DesktopWindowManager(displays: [display], observesScreenParameterChanges: false)
        let monitor = PowerAndOcclusionMonitor(displays: [display], windowSnapshotProvider: snapshots,
                                                systemPowerProvider: MutableSystemPowerProvider())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let assets = root.appendingPathComponent("assets")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KabeConfigStore(fileURL: root.appendingPathComponent("config.json"))
        try store.update { $0.assetsPath = assets }
        let coordinator = DesktopWallpaperCoordinator(windowManager: manager, powerMonitor: monitor, configStore: store)
        defer { coordinator.teardown() }

        let project = WallpaperProject(title: "Synthetic", type: .scene, file: "fixture.json")
        // Only the configured assets mount contains the referenced scene.
        let document = #"{"general":{"clearenabled":true,"clearcolor":{"value":"1 0 0","user":"tint"}},"objects":[]}"#
        try Data(document.utf8).write(to: assets.appendingPathComponent(project.file))
        let vfs = CompositeVFS(mounts: [MemoryVFSMount(files: ["project.json": try JSONEncoder().encode(project)])])
        let loaded = try await coordinator.loadWallpaper(project: project, resourceProvider: .vfs(vfs), for: display.id)
        let renderer = try XCTUnwrap(loaded as? SceneDesktopRenderer)
        let view = try XCTUnwrap(renderer.view as? MTKView)
        XCTAssertTrue(manager.window(for: display.id)?.contentView === view)
        XCTAssertTrue(view.isPaused, "MTKView's own display link must remain permanently paused")
        XCTAssertFalse(renderer.isRenderingPaused)
        XCTAssertTrue(renderer.hasDisplayLink)
        XCTAssertFalse(renderer.displayLinkIsPaused)
        var presentedDrawables: [ObjectIdentifier] = []
        renderer.onDrawablePresented = { presentedDrawables.append($0) }
        renderer.draw(in: view)
        try await Task.sleep(for: .milliseconds(50))
        renderer.draw(in: view)
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.currentMetrics().frameTimeMsP50 == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(coordinator.currentMetrics().frameTimeMsP50, 0, "No completed MTKView drawable")
        XCTAssertGreaterThanOrEqual(
            Set(presentedDrawables).count, 2,
            "Consecutive frames must acquire distinct CAMetalDrawable instances instead of reusing a cached MTKView.currentDrawable"
        )

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 8, height: 8, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget]
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        func pixel() throws -> [UInt8] {
            let commands = try XCTUnwrap(renderer.renderFrame(to: target))
            commands.waitUntilCompleted()
            XCTAssertEqual(commands.status, .completed, "\(String(describing: commands.error))")
            var rgba = [UInt8](repeating: 0, count: 4)
            target.getBytes(&rgba, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            return rgba
        }
        XCTAssertEqual(try pixel(), [255, 0, 0, 255])
        coordinator.updateUserProperties(["tint": .color(r: 0, g: 1, b: 0)], for: display.id)
        XCTAssertEqual(try pixel(), [0, 255, 0, 255])
        XCTAssertGreaterThan(coordinator.currentMetrics().frameTimeMsP50, 0)

        var policy = PowerPolicy.balanced
        policy.occludedDesktopAction = .pause
        policy.targetFPS = 24
        coordinator.updatePowerPolicy(policy)
        XCTAssertEqual(view.preferredFramesPerSecond, 24)
        let frameRateRange = try XCTUnwrap(renderer.displayLinkFrameRateRange)
        XCTAssertEqual(frameRateRange.minimum, Float(24))
        XCTAssertEqual(frameRateRange.maximum, Float(24))
        XCTAssertEqual(frameRateRange.preferred, Float(24))
        for _ in 0..<4 {
            renderer.setPaused(true)
            XCTAssertTrue(renderer.isRenderingPaused)
            XCTAssertTrue(renderer.displayLinkIsPaused)
            renderer.setPaused(false)
            XCTAssertFalse(renderer.isRenderingPaused)
            XCTAssertFalse(renderer.displayLinkIsPaused)
        }
        renderer.setTargetFPS(30)
        XCTAssertEqual(renderer.displayLinkFrameRateRange?.minimum, Float(30))
        XCTAssertEqual(renderer.displayLinkFrameRateRange?.maximum, Float(30))
        renderer.setTargetFPS(24)
        let oldSize = view.drawableSize
        policy.resolutionScale = 0.5
        coordinator.updatePowerPolicy(policy)
        XCTAssertEqual(view.drawableSize.width, oldSize.width / 2, accuracy: 1)

        for (width, expectedState) in [(100, PlaybackState.pausedByFullscreen), (96, .pausedByOcclusion)] {
            snapshots.windows = [TestFixtures.window(owner: "Editor", bounds: CGRect(x: 0, y: 0, width: width, height: 100))]
            monitor.evaluateNow()
            XCTAssertTrue(view.isPaused)
            XCTAssertTrue(renderer.isRenderingPaused)
            XCTAssertTrue(renderer.displayLinkIsPaused)
            XCTAssertNil(try renderer.renderFrame(to: target))
            XCTAssertEqual(coordinator.currentMetrics().activePlaybackState, expectedState)
            snapshots.windows = []
            monitor.evaluateNow()
            XCTAssertTrue(view.isPaused)
            XCTAssertFalse(renderer.isRenderingPaused)
            XCTAssertFalse(renderer.displayLinkIsPaused)
            XCTAssertEqual(try pixel(), [0, 255, 0, 255])
        }
        coordinator.teardown()
        XCTAssertTrue(view.isPaused)
        XCTAssertTrue(renderer.isRenderingPaused)
        XCTAssertFalse(renderer.hasDisplayLink)
        XCTAssertNil(view.delegate)
        XCTAssertNil(view.window)
        XCTAssertNil(coordinator.renderer(for: display.id))
        XCTAssertTrue(manager.windowsByDisplay.isEmpty)
        XCTAssertEqual(coordinator.currentMetrics().activePlaybackState, .stopped)
    }
}
