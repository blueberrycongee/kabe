import Accelerate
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

    private static func check(_ error: vImage_Error, _ name: String) throws {
        guard error == kvImageNoError else { throw KabeError.ioError("\(name) failed with vImage error \(error)") }
    }

    private static func scalePlanar8(_ data: Data, width: Int, height: Int, toWidth dw: Int, toHeight dh: Int) throws -> Data {
        guard width != dw || height != dh else { return data }
        var out = Data(count: dw * dh)
        let error = out.withUnsafeMutableBytes { dstBytes in
            data.withUnsafeBytes { srcBytes in
                var src = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBytes.baseAddress!), height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: width)
                var dst = vImage_Buffer(
                    data: dstBytes.baseAddress!, height: vImagePixelCount(dh),
                    width: vImagePixelCount(dw), rowBytes: dw)
                return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        try check(error, "Planar8 texture scale")
        return out
    }

    private static func scaleRGBA8888(_ data: Data, width: Int, height: Int, toWidth dw: Int, toHeight dh: Int) throws -> Data {
        guard width != dw || height != dh else { return data }
        var out = Data(count: dw * dh * 4)
        let error = out.withUnsafeMutableBytes { dstBytes in
            data.withUnsafeBytes { srcBytes in
                var src = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBytes.baseAddress!), height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: width * 4)
                var dst = vImage_Buffer(
                    data: dstBytes.baseAddress!, height: vImagePixelCount(dh),
                    width: vImagePixelCount(dw), rowBytes: dw * 4)
                return vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        try check(error, "RGBA8888 texture scale")
        return out
    }

    private static func scaleRG88(_ data: Data, width: Int, height: Int, toWidth dw: Int, toHeight dh: Int) throws -> Data {
        guard width != dw || height != dh else { return data }
        let count = width * height
        var planes = [Data(count: count), Data(count: count)]
        data.withUnsafeBytes { src in
            for channel in 0..<2 {
                planes[channel].withUnsafeMutableBytes { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    for i in 0..<count { d.storeBytes(of: s.load(fromByteOffset: i * 2 + channel, as: UInt8.self), toByteOffset: i, as: UInt8.self) }
                }
            }
        }
        let scaled = try planes.map { try scalePlanar8($0, width: width, height: height, toWidth: dw, toHeight: dh) }
        var out = Data(count: dw * dh * 2)
        out.withUnsafeMutableBytes { dstBytes in
            guard let dst = dstBytes.baseAddress else { return }
            for channel in 0..<2 {
                scaled[channel].withUnsafeBytes { srcBytes in
                    guard let src = srcBytes.baseAddress else { return }
                    for i in 0..<(dw * dh) {
                        dst.storeBytes(of: src.load(fromByteOffset: i, as: UInt8.self), toByteOffset: i * 2 + channel, as: UInt8.self)
                    }
                }
            }
        }
        return out
    }

    private static func scaledUploadData(_ data: Data, format: TexFormat, width: Int, height: Int, toWidth dw: Int, toHeight dh: Int) throws -> Data {
        switch format {
        case .rgba8888: return try scaleRGBA8888(data, width: width, height: height, toWidth: dw, toHeight: dh)
        case .rg88: return try scaleRG88(data, width: width, height: height, toWidth: dw, toHeight: dh)
        case .r8: return try scalePlanar8(data, width: width, height: height, toWidth: dw, toHeight: dh)
        default: return uploadData(data, format: format)
        }
    }

    public static func upload(
        _ file: TexFile, imageIndex: Int = 0, device: any MTLDevice, maxDimension: Int? = nil
    ) throws -> any MTLTexture {
        guard file.embeddedVideoData == nil, file.images.indices.contains(imageIndex),
              let first = file.images[imageIndex].first else { throw KabeError.invalidFormat("Not a texture image") }
        if let maxDimension, maxDimension < 1 { throw KabeError.invalidFormat("Invalid texture maximum dimension") }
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

        let cap = maxDimension ?? Int.max
        let scalable = maxDimension != nil && [.rgba8888, .rg88, .r8].contains(format)
        let longest = max(first.width, first.height)
        let shouldScale = scalable && longest > cap
        let baseWidth: Int, baseHeight: Int
        if shouldScale {
            let scale = Double(cap) / Double(longest)
            baseWidth = max(1, min(cap, Int((Double(first.width) * scale).rounded())))
            baseHeight = max(1, min(cap, Int((Double(first.height) * scale).rounded())))
        } else {
            baseWidth = first.width
            baseHeight = first.height
        }

        var uploadMips: [TexMipmap] = []
        uploadMips.reserveCapacity(mips.count)
        for level in mips.indices {
            let source = mips[level]
            let width = max(1, baseWidth >> level), height = max(1, baseHeight >> level)
            let data: Data
            if shouldScale {
                data = try scaledUploadData(
                    mips[0].data, format: format, width: first.width, height: first.height, toWidth: width, toHeight: height)
            } else {
                data = uploadData(source.data, format: format)
            }
            uploadMips.append(TexMipmap(width: width, height: height, data: data))
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.metalPixelFormat,
                                                         width: baseWidth, height: baseHeight, mipmapped: false)
        d.mipmapLevelCount = uploadMips.count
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
