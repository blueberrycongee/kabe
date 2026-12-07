import Foundation
import KabeCore
import KabeVideo
import KabeWeb
import XCTest
@testable import KabeDesktop

final class VideoAndWebRendererOptimizationTests: XCTestCase {
    func testFFmpegScaledOutputDimensionsPreserves1080pAndDownscales4K() {
        let hd = FFmpegVideoDecoder.scaledOutputDimensions(width: 1920, height: 1080)
        XCTAssertEqual(hd.width, 1920)
        XCTAssertEqual(hd.height, 1080)

        let uhd = FFmpegVideoDecoder.scaledOutputDimensions(width: 3840, height: 2160)
        XCTAssertEqual(uhd.width, 1920)
        XCTAssertEqual(uhd.height, 1080)

        let oddAspect = FFmpegVideoDecoder.scaledOutputDimensions(width: 3500, height: 2333)
        XCTAssertEqual(oddAspect.width, 1920)
        XCTAssertEqual(oddAspect.height % 2, 0)

        XCTAssertNil(
            FFmpegVideoDecoder.videoFilterString(
                sourceWidth: 1920, sourceHeight: 1080, sourceFrameRate: 30, maxFPS: 30
            )
        )
        XCTAssertEqual(
            FFmpegVideoDecoder.videoFilterString(
                sourceWidth: 3840, sourceHeight: 2160, sourceFrameRate: 60, maxFPS: 30
            ),
            "scale=1920:1080,fps=30"
        )
    }

    @MainActor
    func testVideoDesktopRendererIsDemandDrivenAndPropagatesMaxFPS() {
        let renderer = VideoDesktopRenderer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        defer { renderer.teardown() }
        renderer.setTargetFPS(24)
        XCTAssertEqual(renderer.controller.configuration.maxFPS, 24)
        XCTAssertFalse(renderer.hasPendingRedrawForTesting)
    }

    @MainActor
    func testWebWallpaperEngineSkipsConsecutiveSilentAudioAndCoalescesPointer() {
        let vfs = CompositeVFS(mounts: [])
        let renderer = WebDesktopRenderer(frame: CGRect(x: 0, y: 0, width: 320, height: 180), vfs: vfs)
        defer { renderer.teardown() }

        renderer.setTargetFPS(24)
        XCTAssertEqual(renderer.engine.audioSpectrumFrameRateLimit, 24)
        XCTAssertEqual(renderer.engine.pointerFrameRateLimit, 24)

        let silence = [Float](repeating: 0, count: 128)
        let active = [Float](repeating: 0.5, count: 128)
        renderer.engine.pushAudioSpectrum(silence, timestamp: 1.0)
        renderer.engine.pushAudioSpectrum(silence, timestamp: 2.0)
        renderer.engine.pushAudioSpectrum(silence, timestamp: 3.0)
        XCTAssertEqual(renderer.engine.audioPushCountForTesting, 1)

        renderer.engine.pushAudioSpectrum(active, timestamp: 4.0)
        XCTAssertEqual(renderer.engine.audioPushCountForTesting, 2)

        renderer.engine.pushAudioSpectrum(silence, timestamp: 5.0)
        renderer.engine.pushAudioSpectrum(silence, timestamp: 6.0)
        XCTAssertEqual(renderer.engine.audioPushCountForTesting, 3)

        // Pointer coalescing: micro-jitter and over-rate moves are skipped; clicks always pass.
        renderer.engine.updatePointer(normalized: CGPoint(x: 0.5, y: 0.5), leftDown: false, timestamp: 10.0)
        renderer.engine.updatePointer(normalized: CGPoint(x: 0.5001, y: 0.5001), leftDown: false, timestamp: 10.5)
        renderer.engine.updatePointer(normalized: CGPoint(x: 0.6, y: 0.6), leftDown: false, timestamp: 10.01)
        XCTAssertEqual(renderer.engine.pointerMovePushCountForTesting, 1)

        renderer.engine.updatePointer(normalized: CGPoint(x: 0.6, y: 0.6), leftDown: true, timestamp: 10.012)
        XCTAssertEqual(renderer.engine.pointerMovePushCountForTesting, 2)
    }

    func testWebWallpaperBridgeIncludesTargetFPSThrottleAndAudioContextSuspend() {
        let bridge = WebWallpaperBridge()
        XCTAssertTrue(bridge.javaScriptSource.contains("__kabeSetTargetFPS"))
        XCTAssertTrue(bridge.javaScriptSource.contains("trackedAudioContexts"))
    }
}
