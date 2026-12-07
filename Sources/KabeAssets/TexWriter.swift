import Foundation
import KabeCore

public enum TexWriter: Sendable {
    /// For an embedded image/video, mip data is the original container, not decoded RGBA.
    public static func write(format: TexFormat, images: [[TexMipmap]], flags: TexFlags = [],
                             imageSize: SIMD2<Int>? = nil, freeImageFormat: Int32 = -1, isVideo: Bool = false,
                             compressed: Bool = false, animation: TexSpriteAnimation? = nil,
                             version: Int = 5, containerVersion b: Int = 4) throws -> Data {
        guard let top = images.first?.first, (1...5).contains(version), (1...4).contains(b),
              !compressed || b >= 2, freeImageFormat == -1 || b >= 3, !isVideo || b == 4,
              !flags.contains(.animated) || animation != nil else { throw KabeError.invalidFormat("TEX writer options") }
        var w = BinaryWriter(), flags = flags
        if animation != nil { flags.insert(.animated) }
        if isVideo { flags.insert(.video) }
        try w.tag("TEXV", version)
        try w.tag("TEXI", 1)
        w.put(format.rawValue)
        w.put(flags.rawValue)
        for n in [top.width, top.height, imageSize?.x ?? top.width, imageSize?.y ?? top.height, 0] { try w.number(n) }
        try w.tag("TEXB", b)
        try w.number(images.count)
        if b >= 3 { w.put(freeImageFormat) }
        if b == 4 { try w.number(isVideo ? 1 : 0) }
        for mips in images {
            try w.number(mips.count)
            for mip in mips {
                if b == 4 && (isVideo || freeImageFormat == 35) {
                    try w.number(1); try w.number(2); try w.string("{}"); try w.number(1)
                }
                try w.number(mip.width)
                try w.number(mip.height)
                if b >= 2 {
                    try w.number(compressed ? 1 : 0)
                    try w.number(compressed ? mip.data.count : 0)
                }
                let stored = compressed ? try LZ4Decoder.compress(mip.data) : mip.data
                try w.number(stored.count)
                w.data.append(stored)
            }
        }
        if let a = animation {
            guard (1...3).contains(a.version) else { throw KabeError.invalidFormat("Sprite version") }
            try w.tag("TEXS", a.version)
            try w.number(a.frames.count)
            if a.version == 3 { try w.number(a.gifWidth); try w.number(a.gifHeight) }
            for f in a.frames {
                try w.number(f.imageId)
                w.float(f.frameTime)
                for v in [f.origin, f.widthAxis, f.heightAxis] {
                    for c in [v.x, v.y] {
                        if a.version == 1 {
                            guard let i = Int32(exactly: c) else { throw KabeError.invalidFormat("TEXS0001 coordinate") }
                            w.put(i)
                        } else { w.float(c) }
                    }
                }
            }
        }
        return w.data
    }
}
