import CoreVideo
import Metal
import XCTest
@testable import KabeVideo

final class MetalTextureConverterTests: XCTestCase {
    func testBGRAPixelBufferConvertsToMetalTexture() throws {
        let converter = try makeConverter()
        let pixelBuffer = try makeBGRAPixelBuffer(width: 128, height: 96)
        fillBGRAPixelBuffer(pixelBuffer)

        let texture = converter.makeTexture(from: pixelBuffer)
        XCTAssertNotNil(texture)
        XCTAssertEqual(texture?.width, 128)
        XCTAssertEqual(texture?.height, 96)
        XCTAssertEqual(texture?.pixelFormat, .bgra8Unorm)
    }

    func testPlanarYCBCRPixelBufferConvertsToZeroCopyTexturePair() throws {
        let converter = try makeConverter()
        let pixelBuffer = try makePlanarYCBCRPixelBuffer(width: 128, height: 96)
        fillPlanarYCBCRPixelBuffer(pixelBuffer)

        let planes = converter.makeTexturePlanes(from: pixelBuffer)
        XCTAssertNotNil(planes)
        XCTAssertNil(planes?.bgra)
        XCTAssertEqual(planes?.y?.width, 128)
        XCTAssertEqual(planes?.y?.height, 96)
        XCTAssertEqual(planes?.y?.pixelFormat, .r8Unorm)
        XCTAssertEqual(planes?.cbcr?.width, 64)
        XCTAssertEqual(planes?.cbcr?.height, 48)
        XCTAssertEqual(planes?.cbcr?.pixelFormat, .rg8Unorm)
        XCTAssertFalse(planes?.isFullRange ?? true)
    }

    private func makeConverter() throws -> MetalTextureConverter {
        do {
            return try MetalTextureConverter()
        } catch {
            throw XCTSkip("Metal is unavailable in this test environment")
        }
    }
}

final class AVVideoWallpaperPlayerTests: XCTestCase {
    func testDecodesMP4ToNonEmptyMetalBackedFrameAndStopsCleanly() throws {
        let ffmpeg = try requireFFmpeg()
        let fixture = try VideoTestFixture(ffmpeg: ffmpeg)
        defer { fixture.cleanup() }
        let mp4 = try fixture.makeMP4()

        let player = AVVideoWallpaperPlayer(configuration: VideoPlaybackConfig(loop: true, playbackRate: 1, volume: 0, isMuted: true))
        try player.load(url: mp4)
        XCTAssertEqual(player.state, .ready)
        try player.play()
        XCTAssertEqual(player.state, .playing)

        let frame = try waitForFrame(in: player, timeout: 6)
        XCTAssertEqual(frame.size, CGSize(width: 128, height: 96))
        XCTAssertTrue(pixelBufferHasVisiblePixels(frame.pixelBuffer))
        XCTAssertNotNil(frame.metalTexture)
        XCTAssertEqual(frame.metalTexture?.width, 128)
        XCTAssertEqual(frame.metalTexture?.height, 96)
        if let texture = frame.metalTexture {
            XCTAssertTrue(metalTextureHasVisiblePixels(texture))
        }

        player.pause()
        XCTAssertEqual(player.state, .paused)
        try player.resume()
        XCTAssertEqual(player.state, .playing)
        player.stop()
        XCTAssertEqual(player.state, .stopped)
    }

    func testLoopingContinuesAcrossPlayerLooperReplicaBoundary() throws {
        let ffmpeg = try requireFFmpeg()
        let fixture = try VideoTestFixture(ffmpeg: ffmpeg)
        defer { fixture.cleanup() }
        let mp4 = try fixture.makeMP4()

        let player = AVVideoWallpaperPlayer(configuration: VideoPlaybackConfig(loop: true, playbackRate: 1, volume: 0, isMuted: true))
        try player.load(url: mp4)
        try player.play()

        var sawLateFirstPass = false
        var sawWrappedFrame = false
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            guard let time = player.latestFrame?.presentationTime else { continue }
            if time > 0.7 {
                sawLateFirstPass = true
            }
            if sawLateFirstPass && time < 0.25 {
                sawWrappedFrame = true
                break
            }
        }
        XCTAssertTrue(sawLateFirstPass)
        XCTAssertTrue(sawWrappedFrame)
        player.stop()
    }
}

final class FFmpegVideoDecoderTests: XCTestCase {
    func testDecodesWebMToNonEmptyMetalBackedFrameAndTerminatesProcess() throws {
        let ffmpeg = try requireFFmpeg()
        let fixture = try VideoTestFixture(ffmpeg: ffmpeg)
        defer { fixture.cleanup() }
        let webm = try fixture.makeWebM()

        let decoder = FFmpegVideoDecoder(
            configuration: VideoPlaybackConfig(loop: true, playbackRate: 1, volume: 0, isMuted: true),
            ffmpegPath: ffmpeg.path
        )
        try decoder.load(url: webm)
        XCTAssertEqual(decoder.state, .ready)
        XCTAssertEqual(decoder.streamInfo?.width, 128)
        XCTAssertEqual(decoder.streamInfo?.height, 96)
        XCTAssertEqual(decoder.streamInfo?.frameRate ?? 0, 30, accuracy: 0.2)

        try decoder.play()
        XCTAssertTrue(decoder.isDecoderProcessRunning)
        let frame = try waitForFrame(in: decoder, timeout: 6)
        XCTAssertEqual(frame.size, CGSize(width: 128, height: 96))
        XCTAssertTrue(pixelBufferHasVisiblePixels(frame.pixelBuffer))
        XCTAssertNotNil(frame.metalTexture)
        XCTAssertEqual(frame.metalTexture?.width, 128)
        XCTAssertEqual(frame.metalTexture?.height, 96)
        if let texture = frame.metalTexture {
            XCTAssertTrue(metalTextureHasVisiblePixels(texture))
        }

        decoder.pause()
        XCTAssertEqual(decoder.state, .paused)
        XCTAssertFalse(decoder.isDecoderProcessRunning)
        XCTAssertEqual(countProcesses(matching: webm.path), 0)

        try decoder.resume()
        XCTAssertTrue(decoder.isDecoderProcessRunning)
        _ = try waitForFrame(in: decoder, timeout: 6)
        decoder.stop()
        XCTAssertEqual(decoder.state, .stopped)
        XCTAssertFalse(decoder.isDecoderProcessRunning)
        XCTAssertEqual(countProcesses(matching: webm.path), 0)
    }
}

final class VideoWallpaperControllerTests: XCTestCase {
    func testRoutesMP4ToAVFoundationAndWebMToFFmpeg() throws {
        let ffmpeg = try requireFFmpeg()
        let fixture = try VideoTestFixture(ffmpeg: ffmpeg)
        defer { fixture.cleanup() }
        let mp4 = try fixture.makeMP4()
        let webm = try fixture.makeWebM()
        let controller = VideoWallpaperController()

        try controller.load(url: mp4)
        XCTAssertEqual(controller.backend, .avFoundation)
        try controller.play()
        _ = try waitForFrame(in: controller, timeout: 6)

        try controller.load(url: webm)
        XCTAssertEqual(controller.backend, .ffmpeg)
        try controller.play()
        _ = try waitForFrame(in: controller, timeout: 6)
        controller.stop()
    }

    func testLoadsEmbeddedMP4DataAndDecodesFrames() throws {
        let ffmpeg = try requireFFmpeg()
        let fixture = try VideoTestFixture(ffmpeg: ffmpeg)
        defer { fixture.cleanup() }
        let mp4 = try fixture.makeMP4()
        let mp4Data = try Data(contentsOf: mp4)
        let controller = VideoWallpaperController()

        try controller.load(data: mp4Data, fileExtension: "mp4")
        XCTAssertEqual(controller.backend, .avFoundation)
        try controller.play()
        let frame = try waitForFrame(in: controller, timeout: 6)
        XCTAssertEqual(frame.size, CGSize(width: 128, height: 96))
        XCTAssertTrue(pixelBufferHasVisiblePixels(frame.pixelBuffer))
        controller.stop()
    }
}

private func requireFFmpeg() throws -> URL {
    guard let url = FFmpegVideoDecoder.locateFFmpeg() else {
        throw XCTSkip("ffmpeg is not installed")
    }
    return url
}

private func waitForFrame(in source: any VideoFrameSource, timeout: TimeInterval) throws -> VideoFrame {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let frame = source.latestFrame {
            return frame
        }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    let diagnostic = (source as? AVVideoWallpaperPlayer)?.debugPlaybackDescription ?? "no diagnostics"
    XCTFail("Timed out waiting for a decoded video frame; state=\(source.state) \(diagnostic)")
    throw NSError(domain: "KabeVideoTests", code: 1)
}

private func waitForFrame(in controller: VideoWallpaperController, timeout: TimeInterval) throws -> VideoFrame {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let frame = controller.latestFrame {
            return frame
        }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    let diagnostic = (controller.activeVideoFrameSource as? AVVideoWallpaperPlayer)?.debugPlaybackDescription ?? "no diagnostics"
    XCTFail("Timed out waiting for a controller video frame; state=\(controller.state) \(diagnostic)")
    throw NSError(domain: "KabeVideoTests", code: 2)
}

private final class VideoTestFixture {
    let ffmpeg: URL
    let directory: URL

    init(ffmpeg: URL) throws {
        self.ffmpeg = ffmpeg
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("KabeVideoTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    func makeMP4() throws -> URL {
        let url = directory.appendingPathComponent("test.mp4")
        if !FileManager.default.fileExists(atPath: url.path) {
            try runFFmpeg(arguments: [
                "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=30",
                "-t", "1", "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                "-movflags", "+faststart", url.path,
            ])
        }
        return url
    }

    func makeWebM() throws -> URL {
        let url = directory.appendingPathComponent("test.webm")
        if !FileManager.default.fileExists(atPath: url.path) {
            try runFFmpeg(arguments: [
                "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=30",
                "-t", "1", "-an", "-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p", "-b:v", "240k",
                url.path,
            ])
        }
        return url
    }

    private func runFFmpeg(arguments: [String]) throws {
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = ffmpeg
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: errorData, encoding: .utf8) ?? "unknown ffmpeg error"
            throw NSError(domain: "KabeVideoTests", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}

private func makeBGRAPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    let attributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer)
    guard status == kCVReturnSuccess, let pixelBuffer else {
        throw NSError(domain: "KabeVideoTests", code: Int(status))
    }
    return pixelBuffer
}

private func fillBGRAPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(pixelBuffer, CVPixelBufferLockFlags(rawValue: 0))
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, CVPixelBufferLockFlags(rawValue: 0)) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in 0..<height {
        for x in 0..<width {
            let pixel = baseAddress.advanced(by: y * bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
            pixel[0] = UInt8((x * 2) & 0xff)
            pixel[1] = UInt8((y * 2) & 0xff)
            pixel[2] = 180
            pixel[3] = 255
        }
    }
}

private func makePlanarYCBCRPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    let attributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
        nil,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attributes as CFDictionary,
        &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
        throw NSError(domain: "KabeVideoTests", code: Int(status))
    }
    return pixelBuffer
}

private func fillPlanarYCBCRPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(pixelBuffer, CVPixelBufferLockFlags(rawValue: 0))
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, CVPixelBufferLockFlags(rawValue: 0)) }
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        for y in 0..<height {
            for x in 0..<width {
                yBase.advanced(by: y * bytesPerRow + x).assumingMemoryBound(to: UInt8.self).pointee = UInt8(40 + ((x + y) % 180))
            }
        }
    }
    if let cbcrBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let chromaWidth = width / 2
        let chromaHeight = height / 2
        for y in 0..<chromaHeight {
            for x in 0..<chromaWidth {
                let texel = cbcrBase.advanced(by: y * bytesPerRow + x * 2).assumingMemoryBound(to: UInt8.self)
                texel[0] = 128
                texel[1] = 128
            }
        }
    }
}

private func pixelBufferHasVisiblePixels(_ pixelBuffer: CVPixelBuffer) -> Bool {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    let format = CVPixelBufferGetPixelFormatType(pixelBuffer)

    if format == kCVPixelFormatType_32BGRA, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in stride(from: 0, to: height, by: max(1, height / 8)) {
            for x in stride(from: 0, to: width, by: max(1, width / 8)) {
                let pixel = baseAddress.advanced(by: y * bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
                if pixel[0] > 12 || pixel[1] > 12 || pixel[2] > 12 {
                    return true
                }
            }
        }
    }

    if CVPixelBufferGetPlaneCount(pixelBuffer) >= 1, let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        for y in stride(from: 0, to: height, by: max(1, height / 8)) {
            for x in stride(from: 0, to: width, by: max(1, width / 8)) {
                if yBase.advanced(by: y * bytesPerRow + x).assumingMemoryBound(to: UInt8.self).pointee > 12 {
                    return true
                }
            }
        }
    }
    return false
}

private func metalTextureHasVisiblePixels(_ texture: any MTLTexture) -> Bool {
    guard texture.storageMode != .private else { return true }
    let bytesPerPixel: Int
    switch texture.pixelFormat {
    case .bgra8Unorm:
        bytesPerPixel = 4
    case .r8Unorm:
        bytesPerPixel = 1
    default:
        return true
    }
    let width = min(texture.width, 32)
    let height = min(texture.height, 32)
    var bytes = [UInt8](repeating: 0, count: width * bytesPerPixel)
    for y in stride(from: 0, to: height, by: max(1, height / 4)) {
        texture.getBytes(
            &bytes,
            bytesPerRow: width * bytesPerPixel,
            from: MTLRegionMake2D(0, y, width, 1),
            mipmapLevel: 0
        )
        if bytes.contains(where: { $0 > 12 }) {
            return true
        }
    }
    return false
}

private func countProcesses(matching needle: String) -> Int {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-axo", "args"]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return 0 }
        return output.split(separator: "\n").filter { line in
            line.contains(needle) && line.contains("ffmpeg") && !line.contains("/bin/ps")
        }.count
    } catch {
        return 0
    }
}
