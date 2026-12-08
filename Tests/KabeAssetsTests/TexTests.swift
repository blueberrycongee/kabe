import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
import simd
@testable import KabeAssets

final class TexTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFElEQVR4nGP4z8DwHwyBNBAwNAAAR0sIeRPxYNAAAAAASUVORK5CYII=")!
    private let pixels = Data([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 128])

    func testTexVersionAndContainerMatrix() throws {
        for v in 1...5 {
            for b in 1...4 {
                for compressed in (b == 1 ? [false] : [false, true]) {
                    let mip = TexMipmap(width: 2, height: 2, data: pixels)
                    let data = try TexWriter.write(format: .rgba8888, images: [[mip], [mip]], flags: [.clampUVs],
                                                   imageSize: [1, 2], compressed: compressed, version: v, containerVersion: b)
                    let tex = try TexParser.parse(data)
                    XCTAssertEqual(tex.images, [[mip], [mip]])
                    XCTAssertEqual(tex.version, v)
                    XCTAssertEqual(tex.containerVersion, b)
                    XCTAssertEqual(tex.textureWidth, 2)
                    XCTAssertEqual(tex.imageWidth, 1)
                    XCTAssertEqual(tex.flags, [.clampUVs])
                }
            }
        }
    }

    func testHandAuthoredTEXB2AndTruncation() throws {
        var bytes = Data("TEXV0002\0TEXI0001\0".utf8)
        bytes.append(contentsOf: [9,0,0,0, 1,0,0,0, 2,0,0,0, 1,0,0,0, 2,0,0,0, 1,0,0,0, 0,0,0,0])
        bytes.append(Data("TEXB0002\0".utf8))
        bytes.append(contentsOf: [1,0,0,0, 1,0,0,0, 2,0,0,0, 1,0,0,0, 1,0,0,0, 2,0,0,0, 3,0,0,0, 0x20,91,42])
        XCTAssertEqual(try TexParser.parse(bytes).images[0][0].data, Data([91, 42]))
        for n in 0..<bytes.count { XCTAssertThrowsError(try TexParser.parse(bytes.prefix(n))) }
        var invalid = bytes
        invalid[8] = 1
        XCTAssertThrowsError(try TexParser.parse(invalid))
        invalid = bytes
        invalid[18] = 254
        XCTAssertThrowsError(try TexParser.parse(invalid))
        invalid = bytes
        invalid[bytes.count - 11] = 3
        XCTAssertThrowsError(try TexParser.parse(invalid))
    }

    func testEmbeddedContainersDecodeToRGBA() throws {
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(
            XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil)), 0, nil))
        for (type, fif) in [(UTType.png, Int32(13)), (.jpeg, 2), (.bmp, 0), (.gif, 25)] {
            let input: Data
            if type == .png { input = png }
            else {
                let output = NSMutableData()
                let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, nil)
                XCTAssertTrue(CGImageDestinationFinalize(dest))
                input = output as Data
            }
            let blob = TexMipmap(width: 2, height: 2, data: input)
            for b in 3...4 {
                let tex = try TexParser.parse(TexWriter.write(format: .dxt5, images: [[blob]], freeImageFormat: fif,
                                                             compressed: true, containerVersion: b))
                XCTAssertEqual(tex.format, .rgba8888)
                XCTAssertEqual(tex.sourceFormat, 4)
                XCTAssertEqual(tex.images[0][0].data.count, 16)
                if type == .png { XCTAssertEqual(tex.images[0][0].data, pixels) }
            }
        }
        let wrongSize = TexMipmap(width: 1, height: 1, data: png)
        XCTAssertThrowsError(try TexParser.parse(TexWriter.write(format: .rgba8888, images: [[wrongSize]], freeImageFormat: 13)))
    }

    func testExactVideoExtractionByBothDiscriminators() throws {
        let mp4 = Data([0, 0, 0, 20]) + Data("ftypisom\0\0\0\0isom".utf8)
        let mip = TexMipmap(width: 320, height: 240, data: mp4)
        for (fif, flag) in [(Int32(35), false), (-1, true)] {
            var data = try TexWriter.write(format: .rgba8888, images: [[mip]], freeImageFormat: fif,
                                           isVideo: flag, compressed: true)
            XCTAssertEqual(try TexParser.parse(data).embeddedVideoData, mp4)
            // The specification's compact MP4 layout has no editor preamble.
            data.removeSubrange(71..<86)
            let compact = try TexParser.parse(data)
            XCTAssertEqual(compact.embeddedVideoData, mp4)
            let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
            XCTAssertThrowsError(try TexMetalUploader.upload(compact, device: device))
        }
    }

    func testStraightAlphaSurvivesEmbeddedPNGAndGPUUpload() throws {
        let input = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAAFUlEQVR4nGM4VeHIWH1GjGG2ll8DAB82BHVq3MybAAAAAElFTkSuQmCC"))
        let expected = Data([202, 120, 65, 1, 123, 204, 22, 0, 155, 42, 78, 128])
        let mip = TexMipmap(width: 3, height: 1, data: input)
        let tex = try TexParser.parse(TexWriter.write(format: .rgba8888, images: [[mip]], freeImageFormat: 13))
        XCTAssertEqual(tex.images[0][0].data, expected)
        let gpu = try TexMetalUploader.upload(tex, device: XCTUnwrap(MTLCreateSystemDefaultDevice()))
        var bytes = Data(count: expected.count)
        bytes.withUnsafeMutableBytes {
            gpu.getBytes($0.baseAddress!, bytesPerRow: 12, from: MTLRegionMake2D(0, 0, 3, 1), mipmapLevel: 0)
        }
        XCTAssertEqual(bytes, expected)
    }

    func testSpriteVersionTimingAndRotatedUVs() throws {
        let size = SIMD2<Int>(8, 4), mip = TexMipmap(width: 8, height: 4, data: Data(repeating: 7, count: 32))
        let a = TexFrame(imageId: 1, frameTime: 0.25, origin: [6, 1], widthAxis: [0, 2], heightAxis: [-4, 0], atlasSize: size)
        let b = TexFrame(imageId: 0, frameTime: 0.75, origin: .zero, widthAxis: [2, 0], heightAxis: [0, 4], atlasSize: size)
        for v in 1...3 {
            let anim = TexSpriteAnimation(version: v, gifWidth: 2, gifHeight: 4, frames: [a, b])
            let data = try TexWriter.write(format: .r8, images: [[mip], [mip]], animation: anim)
            let parsed = try XCTUnwrap(TexParser.parse(data).animation)
            XCTAssertEqual(parsed.version, v)
            XCTAssertEqual(parsed.gifWidth, 2)
            XCTAssertEqual(parsed.gifHeight, 4)
            XCTAssertEqual(parsed.duration, 1)
            XCTAssertEqual(parsed.sampleFrame(at: 0)?.imageId, 1)
            XCTAssertEqual(parsed.sampleFrame(at: 0.25)?.imageId, 0)
            XCTAssertEqual(parsed.sampleFrame(at: 4)?.imageId, 1)
            XCTAssertEqual(parsed.sampleFrame(at: -0.1)?.imageId, 0)
            let matrix = parsed.frames[0].uvTransform
            XCTAssertEqual(matrix * SIMD3<Float>(1, 0, 1), SIMD3(0.75, 0.5, 1))
            XCTAssertEqual(matrix * SIMD3<Float>(0, 1, 1), SIMD3(-0.25, 0.25, 1))
        }
    }

    func testRealMetalMipUploadAndReadback() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let cases: [(TexFormat, MTLPixelFormat, Int, Int)] = [
            (.rgba8888, .rgba8Unorm, 1, 4), (.rg88, .rg8Unorm, 1, 2), (.r8, .r8Unorm, 1, 1),
            (.dxt1, .bc1_rgba, 4, 8), (.dxt3, .bc2_rgba, 4, 16), (.dxt5, .bc3_rgba, 4, 16),
            (.bc7, .bc7_rgbaUnorm, 4, 16), (.rgba16F, .rgba16Float, 1, 8),
            (.r16F, .r16Float, 1, 2), (.rg16F, .rg16Float, 1, 4),
        ]
        for (format, pixel, block, stride) in cases {
            var mips: [TexMipmap] = []
            for size in [8, 4, 2, 1] {
                let blocks = (size + block - 1) / block
                let bytes = Data((0..<blocks * blocks * stride).map { UInt8(truncatingIfNeeded: size + $0) })
                mips.append(TexMipmap(width: size, height: size, data: bytes))
            }
            let tex = try TexParser.parse(TexWriter.write(format: format, images: [mips], compressed: true))
            let gpu = try TexMetalUploader.upload(tex, device: device)
            XCTAssertEqual(gpu.pixelFormat, pixel)
            XCTAssertEqual(gpu.width, 8)
            XCTAssertEqual(gpu.height, 8)
            XCTAssertEqual(gpu.mipmapLevelCount, 4)
            for (level, mip) in mips.enumerated() {
                var actual = Data(count: mip.data.count)
                actual.withUnsafeMutableBytes {
                    gpu.getBytes($0.baseAddress!, bytesPerRow: (mip.width + block - 1) / block * stride,
                                 from: MTLRegionMake2D(0, 0, mip.width, mip.height), mipmapLevel: level)
                }
                XCTAssertEqual(actual, mip.data, "\(format) mip \(level)")
            }
        }
    }

    func testSamplerAndInvalidMipChain() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for flags: TexFlags in [[], .clampUVs, .noInterpolation, [.clampUVs, .noInterpolation]] {
            let s = TexMetalUploader.samplerDescriptor(for: flags)
            XCTAssertNotNil(device.makeSamplerState(descriptor: s))
            XCTAssertEqual(s.sAddressMode, flags.contains(.clampUVs) ? .clampToEdge : .repeat)
            XCTAssertEqual(s.tAddressMode, s.sAddressMode)
            XCTAssertEqual(s.minFilter, flags.contains(.noInterpolation) ? .nearest : .linear)
            XCTAssertEqual(s.magFilter, s.minFilter)
        }
        let m = TexMipmap(width: 2, height: 2, data: pixels)
        let tex = try TexParser.parse(TexWriter.write(format: .rgba8888, images: [[m, m]]))
        XCTAssertThrowsError(try TexMetalUploader.upload(tex, device: device))
        XCTAssertThrowsError(try TexMetalUploader.upload(tex, imageIndex: 1, device: device))
    }

    func testLegacyPackedFormatsUploadAsMetalCompatiblePixels() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let rgb = Data([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255])
        let rgb565 = Data([0x00, 0xf8, 0xe0, 0x07, 0x1f, 0x00, 0xff, 0xff])
        let half = Data([0x00, 0x3c, 0x00, 0x00, 0x00, 0x00])
        for (format, payload) in [(TexFormat.rgb888, rgb), (.rgb565, rgb565), (.rgb16F, half)] {
            let width = format == .rgb16F ? 1 : 2, height = format == .rgb16F ? 1 : 2
            let tex = try TexParser.parse(TexWriter.write(format: format, images: [[TexMipmap(width: width, height: height, data: payload)]]))
            let gpu = try TexMetalUploader.upload(tex, device: device)
            XCTAssertEqual(gpu.pixelFormat, format == .rgb16F ? .rgba16Float : .rgba8Unorm)
            var out = Data(count: width * height * (format == .rgb16F ? 8 : 4))
            out.withUnsafeMutableBytes {
                gpu.getBytes($0.baseAddress!, bytesPerRow: width * (format == .rgb16F ? 8 : 4),
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            if format == .rgb888 { XCTAssertEqual(out, Data([255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255])) }
            if format == .rgb565 { XCTAssertEqual(out, Data([255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255])) }
            if format == .rgb16F { XCTAssertEqual(out, Data([0x00,0x3c, 0,0, 0,0, 0x00,0x3c])) }
        }
    }

    func testRealKobeniMaskFormatsAndCompressedPuppetTexture() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kabe/Workshops/kobeni-wallpaper/materials")
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let maskURL = root.appendingPathComponent("masks/shake_mask_5355aef9.tex")
        if FileManager.default.fileExists(atPath: maskURL.path) {
            let mask = try TexParser.parse(Data(contentsOf: maskURL))
            XCTAssertEqual(mask.format, .rg88)
            XCTAssertEqual(mask.images[0][0].data.count, mask.format.byteCount(mask.images[0][0].width, mask.images[0][0].height))
            let center = (mask.images[0][0].height / 2 * mask.images[0][0].width + mask.images[0][0].width / 2) * 2
            // Flow masks are centered on the shake shader's neutral point (~0.498 in normalized RG).
            XCTAssertEqual(Int(mask.images[0][0].data[center]), 127, accuracy: 4)
            XCTAssertEqual(Int(mask.images[0][0].data[center + 1]), 127, accuracy: 4)
            let gpu = try TexMetalUploader.upload(mask, device: XCTUnwrap(MTLCreateSystemDefaultDevice()))
            XCTAssertEqual(gpu.pixelFormat, .rg8Unorm)
        }
        let sheet = try TexParser.parse(Data(contentsOf: root.appendingPathComponent("kobeni character sheet.tex")))
        XCTAssertEqual(sheet.format, .dxt5)
        XCTAssertEqual(sheet.images[0].count, 4)
        XCTAssertEqual(sheet.images[0][0].data.count, sheet.format.byteCount(sheet.images[0][0].width, sheet.images[0][0].height))
    }

    func testTexV5VideoTextureFlagParsesEmbeddedMP4() throws {
        var raw = Data()
        func appendLE(_ value: Int32) {
            var le = value.littleEndian
            raw.append(Data(bytes: &le, count: 4))
        }
        func appendTag(_ s: String) {
            raw.append(contentsOf: s.utf8)
            raw.append(0)
        }
        let fakeMP4 = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D])
        appendTag("TEXV0005")
        appendTag("TEXI0001")
        appendLE(0) // RGBA8888
        appendLE(Int32(TexFlags.clampUVs.rawValue | TexFlags.videoTexture.rawValue)) // 0x22
        appendLE(3840)
        appendLE(2160)
        appendLE(3840)
        appendLE(2160)
        appendLE(0) // unkInt
        appendTag("TEXB0004")
        appendLE(1) // image count
        appendLE(-1) // fif = -1 (video texture)
        appendLE(0) // videoFlag = 0 (signaled via flags bit 5 instead)
        appendLE(1) // mip count
        appendLE(3840)
        appendLE(2160)
        appendLE(0) // lz4 = 0
        appendLE(0) // decompressedSize = 0
        appendLE(Int32(fakeMP4.count))
        raw.append(fakeMP4)

        let parsed = try TexParser.parse(raw)
        XCTAssertTrue(parsed.flags.contains(.videoTexture))
        XCTAssertTrue(parsed.flags.contains(.clampUVs))
        XCTAssertEqual(parsed.imageWidth, 3840)
        XCTAssertEqual(parsed.imageHeight, 2160)
        XCTAssertEqual(parsed.embeddedVideoData, fakeMP4)
    }

}
