import CoreVideo
import Foundation
import KabeCore
import KabeVideo
import KabeWeb
import Metal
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

    @MainActor
    func testVideoDesktopRendererQuadFillsAndFitsWithoutCornerClippingOrSmearing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal unavailable")
        }
        let srcW = 160, srcH = 90
        let dstW = 160, dstH = 100

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: srcW, height: srcH, mipmapped: false
        )
        srcDesc.usage = [.shaderRead]
        guard let srcTex = device.makeTexture(descriptor: srcDesc) else {
            XCTFail("Failed to create source texture")
            return
        }
        // Top half cyan (BGRA 220,180,40,255), bottom half magenta (BGRA 200,50,220,255)
        var srcPixels = [UInt8](repeating: 0, count: srcW * srcH * 4)
        for y in 0..<srcH {
            let isTop = y < srcH / 2
            for x in 0..<srcW {
                let i = (y * srcW + x) * 4
                srcPixels[i + 0] = isTop ? 220 : 200
                srcPixels[i + 1] = isTop ? 180 : 50
                srcPixels[i + 2] = isTop ? 40 : 220
                srcPixels[i + 3] = 255
            }
        }
        srcTex.replace(
            region: MTLRegionMake2D(0, 0, srcW, srcH), mipmapLevel: 0,
            withBytes: srcPixels, bytesPerRow: srcW * 4
        )

        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, srcW, srcH, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        let unwrappedBuffer = try XCTUnwrap(pixelBuffer)
        let frame = VideoFrame(
            pixelBuffer: unwrappedBuffer,
            metalTexture: srcTex,
            presentationTime: 0,
            size: CGSize(width: srcW, height: srcH)
        )

        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: dstW, height: dstH, mipmapped: false
        )
        dstDesc.usage = [.renderTarget, .shaderRead]
        dstDesc.storageMode = .shared
        let dstTex = try XCTUnwrap(device.makeTexture(descriptor: dstDesc))

        func readPixel(_ tex: any MTLTexture, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
            var p = [UInt8](repeating: 0, count: 4)
            tex.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return (p[0], p[1], p[2], p[3])
        }

        // 1. .fill mode: entire 16:10 viewport including all 4 corners must be video content (no bars, no clipping).
        let fillRenderer = VideoDesktopRenderer(
            frame: CGRect(x: 0, y: 0, width: dstW, height: dstH),
            configuration: VideoPlaybackConfig(scalingMode: .fill)
        )
        defer { fillRenderer.teardown() }
        XCTAssertTrue(fillRenderer.renderOffscreenForTesting(frame: frame, into: dstTex))
        for (x, y) in [(0, 0), (dstW - 1, 0)] {
            let p = readPixel(dstTex, x: x, y: y)
            XCTAssertGreaterThan(p.1, 150, "Top corner (\(x),\(y)) should be cyan in .fill mode, got \(p)")
        }
        for (x, y) in [(0, dstH - 1), (dstW - 1, dstH - 1)] {
            let p = readPixel(dstTex, x: x, y: y)
            XCTAssertGreaterThan(p.2, 180, "Bottom corner (\(x),\(y)) should be magenta in .fill mode, got \(p)")
        }

        // 2. .fit mode: top/bottom bars are symmetric opaque black, and top-right video corner is NOT clipped.
        let fitRenderer = VideoDesktopRenderer(
            frame: CGRect(x: 0, y: 0, width: dstW, height: dstH),
            configuration: VideoPlaybackConfig(scalingMode: .fit)
        )
        defer { fitRenderer.teardown() }
        XCTAssertTrue(fitRenderer.renderOffscreenForTesting(frame: frame, into: dstTex))
        // y=0 and y=99 are inside the 5px top/bottom letterbox bars -> must be black (no top edge smearing).
        for (x, y) in [(10, 0), (dstW - 10, 0), (10, dstH - 1), (dstW - 10, dstH - 1)] {
            let p = readPixel(dstTex, x: x, y: y)
            XCTAssertEqual(p.0, 0, "Letterbox pixel (\(x),\(y)) should be black, got \(p)")
            XCTAssertEqual(p.1, 0, "Letterbox pixel (\(x),\(y)) should be black, got \(p)")
            XCTAssertEqual(p.2, 0, "Letterbox pixel (\(x),\(y)) should be black, got \(p)")
            XCTAssertEqual(p.3, 255, "Letterbox pixel (\(x),\(y)) should be opaque, got \(p)")
        }
        // Inside the top-right corner of the letterboxed video (x=158, y=10) -> must be cyan, NOT triangle-clipped!
        let topRightVideo = readPixel(dstTex, x: dstW - 2, y: 10)
        XCTAssertGreaterThan(topRightVideo.1, 150, "Top-right video corner must not be clipped in .fit mode, got \(topRightVideo)")
    }
}
