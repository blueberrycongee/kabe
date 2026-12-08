import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import KabeCore

public enum TexParser: Sendable {
    static let dimensions = 1...32768

    public static func parse(_ data: Data) throws -> TexFile {
        var r = BinaryReader(data)
        let version = try r.version("TEXV", 1...5)
        _ = try r.version("TEXI", 1...1)
        let sourceFormat = try r.readInt32(), flags = TexFlags(rawValue: try r.readUInt32())
        let width = try r.count("texture width", dimensions), height = try r.count("texture height", dimensions)
        let iw = try r.count("image width", dimensions), ih = try r.count("image height", dimensions)
        _ = try r.readUInt32()
        let container = try r.version("TEXB", 1...4), count = try r.count("images", 1...65536)
        let fif = container >= 3 ? try r.readInt32() : -1
        let videoFlag = container == 4 ? try r.count("video flag", 0...1) : 0
        let video = container == 4 && (fif == 35 || videoFlag == 1 || flags.contains(.video) || flags.contains(.videoTexture))
        guard let format = (fif == -1 && !video ? TexFormat(rawValue: sourceFormat) : .rgba8888) else {
            throw KabeError.unsupportedVersion("Raw TEX pixel format \(sourceFormat)")
        }
        var images: [[TexMipmap]] = [], mp4: Data?
        var budget = LZ4Decoder.byteLimit
        for _ in 0..<count {
            let levels = try r.count("mip count", 1...32)
            guard !video || (count == 1 && levels == 1) else { throw KabeError.invalidFormat("MP4 mip chain") }
            var mips: [TexMipmap] = []
            for _ in 0..<levels {
                // MP4 mips may carry two editor words, a JSON C string, and a reserved word.
                if video {
                    var plain = r
                    if (try? mipHeader(&plain, container: container)).map({ $0.bytes == plain.remaining }) != true {
                        try r.skip(8)
                        _ = try r.readNullTerminatedString()
                        try r.skip(4)
                    }
                }
                let h = try mipHeader(&r, container: container)
                let size = h.compressed ? h.expanded : h.bytes
                guard size <= budget else { throw KabeError.resourceLimitExceeded("TEX payload") }
                if fif == -1 && !video && format.byteCount(h.w, h.h) != size {
                    throw KabeError.corruptedData("Raw mip byte count does not match \(h.w)x\(h.h) \(format)")
                }
                var payload = try r.readBytes(h.bytes)
                if h.compressed { payload = try LZ4Decoder.decompress(payload, decompressedSize: size) }
                if video { mp4 = payload }
                else if fif != -1 {
                    guard format.byteCount(h.w, h.h) <= budget else {
                        throw KabeError.resourceLimitExceeded("Decoded TEX bitmap")
                    }
                    payload = try rgba(payload, width: h.w, height: h.h)
                }
                budget -= payload.count
                mips.append(TexMipmap(width: h.w, height: h.h, data: payload))
            }
            images.append(mips)
        }
        let animation = flags.contains(.animated) && !video ? try sprites(&r, images: images) : nil
        guard r.remaining == 0 else { throw KabeError.corruptedData("Trailing TEX bytes at \(r.offset)") }
        return TexFile(version: version, containerVersion: container, flags: flags, format: format,
                       sourceFormat: sourceFormat, textureWidth: width, textureHeight: height,
                       imageWidth: iw, imageHeight: ih, freeImageFormat: fif, images: images,
                       animation: animation, embeddedVideoData: mp4)
    }

    private static func mipHeader(_ r: inout BinaryReader, container: Int) throws
        -> (w: Int, h: Int, compressed: Bool, expanded: Int, bytes: Int) {
        let w = try r.count("mip width", dimensions), h = try r.count("mip height", dimensions)
        let compressed = try container >= 2 && r.count("compression", 0...1) == 1
        let expanded = container >= 2 ? try r.count("expanded bytes") : 0
        return (w, h, compressed, expanded, try r.count("stored bytes", 1...Int(Int32.max)))
    }

    private static func sprites(_ r: inout BinaryReader, images: [[TexMipmap]]) throws -> TexSpriteAnimation {
        let v = try r.version("TEXS", 1...3), count = try r.count("sprite count", 1...1_000_000)
        let width = v == 3 ? try r.count("GIF width", dimensions) : 0
        let height = v == 3 ? try r.count("GIF height", dimensions) : 0
        guard count <= r.remaining / 32 else { throw KabeError.corruptedData("Truncated sprite table") }
        var frames: [TexFrame] = []
        for _ in 0..<count {
            let id = try r.count("sprite image", 0...images.count - 1), time = try r.finite()
            guard time >= 0 else { throw KabeError.invalidFormat("Negative sprite duration") }
            func coordinate() throws -> Float { v == 1 ? Float(try r.readInt32()) : try r.finite() }
            let origin = try SIMD2(coordinate(), coordinate()), x = try SIMD2(coordinate(), coordinate())
            let y = try SIMD2(coordinate(), coordinate()), mip = images[id][0]
            frames.append(.init(imageId: id, frameTime: time, origin: origin, widthAxis: x, heightAxis: y,
                                atlasSize: SIMD2(mip.width, mip.height)))
        }
        func length(_ vector: SIMD2<Float>) throws -> Int {
            let value = hypot(Double(vector.x), Double(vector.y)).rounded()
            guard value <= Double(Int32.max) else { throw KabeError.invalidFormat("Sprite axis too large") }
            return Int(value)
        }
        return try TexSpriteAnimation(version: v, gifWidth: v == 3 ? width : length(frames[0].widthAxis),
                                      gifHeight: v == 3 ? height : length(frames[0].heightAxis), frames: frames)
    }

    private static func rgba(_ data: Data, width: Int, height: Int) throws -> Data {
        try autoreleasepool {
            let decodeOptions = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false
            ] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  props[kCGImagePropertyPixelWidth] as? Int == width, props[kCGImagePropertyPixelHeight] as? Int == height,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions), image.width == width, image.height == height,
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else {
                throw KabeError.corruptedData("Invalid embedded image or mismatched dimensions")
            }
            // CGContext would premultiply, destroying RGB in fully transparent and low-alpha texels.
            let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.last.rawValue)
            guard var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space, bitmapInfo: info) else {
                throw KabeError.invalidFormat("Cannot create straight-alpha RGBA format")
            }
            var pixels = Data(count: width * height * 4)
            let status = pixels.withUnsafeMutableBytes { buf in
                var dst = vImage_Buffer(data: buf.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                return vImageBuffer_InitWithCGImage(&dst, &format, nil, image, vImage_Flags(kvImageNoAllocate))
            }
            guard status == kvImageNoError else { throw KabeError.corruptedData("Image conversion failed: \(status)") }
            return pixels
        }
    }
}
