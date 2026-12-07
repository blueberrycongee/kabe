import Foundation
import KabeCore
import Metal

extension TexFormat {
    public var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .rgba8888: .rgba8Unorm
        case .rg88: .rg8Unorm
        case .r8: .r8Unorm
        case .dxt1: .bc1_rgba
        case .dxt3: .bc2_rgba
        case .dxt5: .bc3_rgba
        case .bc7: .bc7_rgbaUnorm
        case .rgba16F: .rgba16Float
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
        for (i, mip) in mips.enumerated() {
            guard mip.width == max(1, first.width >> i), mip.height == max(1, first.height >> i),
                  mip.data.count == format.byteCount(mip.width, mip.height) else {
                throw KabeError.corruptedData("Invalid mip \(i) for upload")
            }
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.metalPixelFormat,
                                                         width: first.width, height: first.height, mipmapped: false)
        d.mipmapLevelCount = mips.count
        d.storageMode = device.hasUnifiedMemory ? .shared : .managed
        d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { throw KabeError.metalUnavailable }
        for (i, mip) in mips.enumerated() {
            mip.data.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, mip.width, mip.height), mipmapLevel: i,
                                withBytes: $0.baseAddress!, bytesPerRow: format.rowBytes(mip.width))
            }
        }
        return texture
    }
}
