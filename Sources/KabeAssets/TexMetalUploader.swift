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

    private enum RGBAChannelCompression: Equatable {
        case opaqueGrayscale
        case uniformAlphaGrayscale
        case twoChannelRG

        var pixelFormat: MTLPixelFormat {
            switch self {
            case .opaqueGrayscale, .uniformAlphaGrayscale: .r8Unorm
            case .twoChannelRG: .rg8Unorm
            }
        }
        var bytesPerPixel: Int {
            switch self {
            case .opaqueGrayscale, .uniformAlphaGrayscale: 1
            case .twoChannelRG: 2
            }
        }
        var swizzle: MTLTextureSwizzleChannels {
            switch self {
            case .opaqueGrayscale:
                MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .one)
            case .uniformAlphaGrayscale:
                MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .red)
            case .twoChannelRG:
                MTLTextureSwizzleChannels(red: .red, green: .green, blue: .zero, alpha: .one)
            }
        }
    }

    @inline(__always)
    private static func rgbaBytes(_ base: UnsafeRawPointer, pixelIndex: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        #if _endian(little)
        let pixel = base.loadUnaligned(fromByteOffset: pixelIndex * 4, as: UInt32.self)
        return (
            UInt8(truncatingIfNeeded: pixel), UInt8(truncatingIfNeeded: pixel >> 8),
            UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 24)
        )
        #else
        let offset = pixelIndex * 4
        return (
            base.load(fromByteOffset: offset, as: UInt8.self), base.load(fromByteOffset: offset + 1, as: UInt8.self),
            base.load(fromByteOffset: offset + 2, as: UInt8.self), base.load(fromByteOffset: offset + 3, as: UInt8.self)
        )
        #endif
    }

    private static func classifyRGBA8888(_ data: Data) -> RGBAChannelCompression? {
        var opaqueGrayscale = true, uniformAlphaGrayscale = true, twoChannelRG = true
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            let count = bytes.count / 4
            var index = 0
            while index < count && (opaqueGrayscale || uniformAlphaGrayscale || twoChannelRG) {
                let pixel = rgbaBytes(base, pixelIndex: index)
                opaqueGrayscale = opaqueGrayscale && pixel.r == pixel.g && pixel.g == pixel.b && pixel.a == 255
                uniformAlphaGrayscale = uniformAlphaGrayscale && pixel.r == pixel.g && pixel.g == pixel.b && pixel.a == pixel.r
                twoChannelRG = twoChannelRG && pixel.b == 0 && pixel.a == 255
                index += 1
            }
        }
        if opaqueGrayscale { return .opaqueGrayscale }
        if uniformAlphaGrayscale { return .uniformAlphaGrayscale }
        return twoChannelRG ? .twoChannelRG : nil
    }

    private static func consistentRGBAChannelCompression(for mips: [TexMipmap]) -> RGBAChannelCompression? {
        var compression: RGBAChannelCompression?
        for mip in mips {
            guard let candidate = classifyRGBA8888(mip.data) else { return nil }
            if let compression, compression != candidate { return nil }
            compression = candidate
        }
        return compression
    }

    private static func packRGBA8888(_ data: Data, compression: RGBAChannelCompression) -> Data {
        let count = data.count / 4
        var out = Data(count: count * compression.bytesPerPixel)
        out.withUnsafeMutableBytes { dstBytes in
            data.withUnsafeBytes { srcBytes in
                guard let dst = dstBytes.baseAddress, let src = srcBytes.baseAddress else { return }
                for index in 0..<count {
                    let pixel = rgbaBytes(src, pixelIndex: index)
                    switch compression {
                    case .opaqueGrayscale, .uniformAlphaGrayscale:
                        dst.storeBytes(of: pixel.r, toByteOffset: index, as: UInt8.self)
                    case .twoChannelRG:
                        dst.storeBytes(of: pixel.r, toByteOffset: index * 2, as: UInt8.self)
                        dst.storeBytes(of: pixel.g, toByteOffset: index * 2 + 1, as: UInt8.self)
                    }
                }
            }
        }
        return out
    }

    public static func upload(
        _ file: TexFile, imageIndex: Int = 0, device: any MTLDevice, maxDimension: Int? = nil,
        allowChannelCompression: Bool = false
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
        let channelCompression =
            allowChannelCompression && format == .rgba8888 ? consistentRGBAChannelCompression(for: uploadMips) : nil
        if let channelCompression {
            for index in uploadMips.indices {
                let mip = uploadMips[index]
                uploadMips[index] = TexMipmap(
                    width: mip.width, height: mip.height, data: packRGBA8888(mip.data, compression: channelCompression))
            }
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: channelCompression?.pixelFormat ?? format.metalPixelFormat,
                                                         width: baseWidth, height: baseHeight, mipmapped: false)
        d.mipmapLevelCount = uploadMips.count
        d.storageMode = device.hasUnifiedMemory ? .shared : .managed
        d.usage = .shaderRead
        if let channelCompression { d.swizzle = channelCompression.swizzle }
        guard let texture = device.makeTexture(descriptor: d) else { throw KabeError.metalUnavailable }
        for (i, mip) in uploadMips.enumerated() {
            mip.data.withUnsafeBytes {
                let rowBytes =
                    channelCompression.map { $0.bytesPerPixel * mip.width } ?? uploadRowBytes(format, width: mip.width)
                texture.replace(region: MTLRegionMake2D(0, 0, mip.width, mip.height), mipmapLevel: i,
                                withBytes: $0.baseAddress!, bytesPerRow: rowBytes)
            }
        }
        return texture
    }
}
