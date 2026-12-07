import Foundation
import Metal
import XCTest
@testable import KabeAssets

final class TexMemoryOptimizationTests: XCTestCase {
    private func texture(
        width: Int, height: Int, data: Data, mipmaps: [TexMipmap]? = nil, maxDimension: Int? = nil,
        allowChannelCompression: Bool = true
    ) throws -> any MTLTexture {
        let mips = mipmaps ?? [TexMipmap(width: width, height: height, data: data)]
        let file = try TexParser.parse(TexWriter.write(format: .rgba8888, images: [mips]))
        return try TexMetalUploader.upload(
            file, device: XCTUnwrap(MTLCreateSystemDefaultDevice()), maxDimension: maxDimension,
            allowChannelCompression: allowChannelCompression)
    }

    private func readback(_ texture: any MTLTexture, width: Int, height: Int, bytesPerPixel: Int) -> Data {
        var out = Data(count: width * height * bytesPerPixel)
        out.withUnsafeMutableBytes {
            texture.getBytes(
                $0.baseAddress!, bytesPerRow: width * bytesPerPixel,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return out
    }

    func testOpaqueGrayscaleCompressesToSwizzledR8OnlyWhenEnabled() throws {
        let rgba = Data([
            17, 17, 17, 255, 91, 91, 91, 255,
            128, 128, 128, 255, 240, 240, 240, 255
        ])
        let plain = try texture(width: 2, height: 2, data: rgba, allowChannelCompression: false)
        XCTAssertEqual(plain.pixelFormat, .rgba8Unorm)
        let compressed = try texture(width: 2, height: 2, data: rgba)
        XCTAssertEqual(compressed.pixelFormat, .r8Unorm)
        XCTAssertEqual(compressed.swizzle.red, .red)
        XCTAssertEqual(compressed.swizzle.green, .red)
        XCTAssertEqual(compressed.swizzle.blue, .red)
        XCTAssertEqual(compressed.swizzle.alpha, .one)
        XCTAssertEqual(readback(compressed, width: 2, height: 2, bytesPerPixel: 1), Data([17, 91, 128, 240]))
    }

    func testUniformAlphaGrayscaleCompressesToR8WithAlphaFromRed() throws {
        let rgba = Data([
            32, 32, 32, 32, 96, 96, 96, 96,
            160, 160, 160, 160, 224, 224, 224, 224
        ])
        let compressed = try texture(width: 2, height: 2, data: rgba)
        XCTAssertEqual(compressed.pixelFormat, .r8Unorm)
        XCTAssertEqual(compressed.swizzle.red, .red)
        XCTAssertEqual(compressed.swizzle.green, .red)
        XCTAssertEqual(compressed.swizzle.blue, .red)
        XCTAssertEqual(compressed.swizzle.alpha, .red)
        XCTAssertEqual(readback(compressed, width: 2, height: 2, bytesPerPixel: 1), Data([32, 96, 160, 224]))
    }

    func testTwoChannelFlowMaskCompressesToSwizzledRG8() throws {
        let rgba = Data([
            12, 120, 0, 255, 130, 40, 0, 255,
            90, 127, 0, 255, 255, 0, 0, 255
        ])
        let compressed = try texture(width: 2, height: 2, data: rgba)
        XCTAssertEqual(compressed.pixelFormat, .rg8Unorm)
        XCTAssertEqual(compressed.swizzle.red, .red)
        XCTAssertEqual(compressed.swizzle.green, .green)
        XCTAssertEqual(compressed.swizzle.blue, .zero)
        XCTAssertEqual(compressed.swizzle.alpha, .one)
        XCTAssertEqual(
            readback(compressed, width: 2, height: 2, bytesPerPixel: 2),
            Data([12, 120, 130, 40, 90, 127, 255, 0]))
    }

    func testConsistentMipChainCompressesEveryLevel() throws {
        func grayMip(_ width: Int, _ height: Int, start: UInt8) -> TexMipmap {
            var data = Data()
            for index in 0..<(width * height) {
                let value = start &+ UInt8(truncatingIfNeeded: index)
                data.append(contentsOf: [value, value, value, 255])
            }
            return TexMipmap(width: width, height: height, data: data)
        }
        let mips = [grayMip(4, 4, start: 20), grayMip(2, 2, start: 80), grayMip(1, 1, start: 140)]
        let compressed = try texture(width: 4, height: 4, data: mips[0].data, mipmaps: mips)
        XCTAssertEqual(compressed.pixelFormat, .r8Unorm)
        XCTAssertEqual(compressed.mipmapLevelCount, 3)
        for (level, mip) in mips.enumerated() {
            var out = Data(count: mip.width * mip.height)
            out.withUnsafeMutableBytes {
                compressed.getBytes(
                    $0.baseAddress!, bytesPerRow: mip.width, from: MTLRegionMake2D(0, 0, mip.width, mip.height),
                    mipmapLevel: level)
            }
            var expected = Data()
            for index in 0..<(mip.width * mip.height) { expected.append(mip.data[index * 4]) }
            XCTAssertEqual(out, expected, "mip \(level)")
        }
    }

    func testNonUniformAndMipInconsistentTexturesRemainRGBA8() throws {
        let color = Data([12, 120, 3, 255])
        let nonUniform = try texture(width: 1, height: 1, data: color)
        XCTAssertEqual(nonUniform.pixelFormat, .rgba8Unorm)

        let base = Data(repeating: 90, count: 4 * 4 * 4).enumerated().map { index, value -> UInt8 in
            index % 4 == 3 ? 255 : value
        }
        var mipData = Data(repeating: 90, count: 2 * 2 * 4)
        mipData[0] = 20
        let mips = [
            TexMipmap(width: 4, height: 4, data: Data(base)),
            TexMipmap(width: 2, height: 2, data: mipData)
        ]
        let inconsistent = try texture(width: 4, height: 4, data: Data(base), mipmaps: mips)
        XCTAssertEqual(inconsistent.pixelFormat, .rgba8Unorm)
    }

    func testCompressionRunsAfterMaximumDimensionScaling() throws {
        var rgba = Data()
        for index in 0..<8 {
            let value = UInt8(40 + index * 12)
            rgba.append(contentsOf: [value, value, value, 255])
        }
        let compressed = try texture(width: 4, height: 2, data: rgba, maxDimension: 2)
        XCTAssertEqual(compressed.pixelFormat, .r8Unorm)
        XCTAssertEqual(compressed.width, 2)
        XCTAssertEqual(compressed.height, 1)
        XCTAssertEqual(readback(compressed, width: 2, height: 1, bytesPerPixel: 1).count, 2)
    }
}
