import Foundation
import KabeCore
import Metal

extension TexFormat {
    public var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .rgba8888, .rgb888, .rgb565: .rgba8Unorm
        case .rg88: .rg8Unorm
        case .r8: .r8Unorm
        case .dxt1: .bc1_rgba
        case .dxt3: .bc2_rgba
        case .dxt5: .bc3_rgba
        case .bc7: .bc7_rgbaUnorm
        case .rgba16F, .rgb16F: .rgba16Float
        case .rgb10a2: .rgb10a2Unorm
        case .r16F: .r16Float
        case .rg16F: .rg16Float
        }
    }
}

public enum TexMetalUploader: Sendable {
    public static func samplerDescriptor(for flags: TexFlags) -> MTLSamplerDescriptor {
        let d = MTLSamplerDescriptor()
        d.sAddressMode = flags.contains(.clampUVs) ? .clampToEdge : .repeat
        d.tAddressMode = d.sAddressMode
        d.rAddressMode = d.sAddressMode
        d.minFilter = flags.contains(.noInterpolation) ? .nearest : .linear
        d.magFilter = d.minFilter
        d.mipFilter = flags.contains(.noInterpolation) ? .nearest : .linear
        return d
    }

    private static func uploadRowBytes(_ format: TexFormat, width: Int) -> Int {
        switch format {
        case .rgb888, .rgb565: width * 4
        case .rgb16F: width * 8
        default: format.rowBytes(width)
        }
    }

    private static func uploadData(_ data: Data, format: TexFormat) -> Data {
        switch format {
        case .rgb888:
            var out = Data(); out.reserveCapacity(data.count / 3 * 4)
            for i in stride(from: 0, to: data.count, by: 3) {
                out.append(data[i]); out.append(data[i + 1]); out.append(data[i + 2]); out.append(255)
            }
            return out
        case .rgb565:
            var out = Data(); out.reserveCapacity(data.count / 2 * 4)
            for i in stride(from: 0, to: data.count, by: 2) {
                let v = UInt16(data[i]) | UInt16(data[i + 1]) << 8
                let r = (v >> 11) & 31, g = (v >> 5) & 63, b = v & 31
                out.append(UInt8((r << 3) | (r >> 2)))
                out.append(UInt8((g << 2) | (g >> 4)))
                out.append(UInt8((b << 3) | (b >> 2)))
                out.append(255)
            }
            return out
        case .rgb16F:
            var out = Data(); out.reserveCapacity(data.count / 6 * 8)
            for i in stride(from: 0, to: data.count, by: 6) {
                for j in stride(from: 0, to: 6, by: 2) {
                    out.append(data[i + j]); out.append(data[i + j + 1])
                }
                out.append(contentsOf: [0x00, 0x3c]) // Float16 alpha 1.0
            }
            return out
        default:
            return data
        }
    }

    public static func upload(_ file: TexFile, imageIndex: Int = 0, device: any MTLDevice) throws -> any MTLTexture {
        guard file.embeddedVideoData == nil, file.images.indices.contains(imageIndex),
              let first = file.images[imageIndex].first else { throw KabeError.invalidFormat("Not a texture image") }
        let mips = file.images[imageIndex], format = file.format
        guard first.width <= 16384, first.height <= 16384,
              mips.count <= Int.bitWidth - max(first.width, first.height).leadingZeroBitCount else {
            throw KabeError.resourceLimitExceeded("Metal texture dimensions or mip count")
        }
        if format.blockSize > 1 && !device.supportsBCTextureCompression {
            throw KabeError.unsupportedVersion("Device cannot sample BC textures")
        }
        var uploadMips: [TexMipmap] = []
        uploadMips.reserveCapacity(mips.count)
        for (i, mip) in mips.enumerated() {
            guard mip.width == max(1, first.width >> i), mip.height == max(1, first.height >> i),
                  mip.data.count == format.byteCount(mip.width, mip.height) else {
                throw KabeError.corruptedData("Invalid mip \(i) for upload")
            }
            uploadMips.append(TexMipmap(width: mip.width, height: mip.height, data: uploadData(mip.data, format: format)))
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.metalPixelFormat,
                                                         width: first.width, height: first.height, mipmapped: false)
        d.mipmapLevelCount = mips.count
        d.storageMode = device.hasUnifiedMemory ? .shared : .managed
        d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { throw KabeError.metalUnavailable }
        for (i, mip) in uploadMips.enumerated() {
            mip.data.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, mip.width, mip.height), mipmapLevel: i,
                                withBytes: $0.baseAddress!, bytesPerRow: uploadRowBytes(format, width: mip.width))
            }
        }
        return texture
    }
}
