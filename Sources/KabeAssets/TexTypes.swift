import Foundation
import KabeCore
import simd

public struct TexFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let noInterpolation = Self(rawValue: 1)
    public static let clampUVs = Self(rawValue: 2)
    public static let animated = Self(rawValue: 4)
    public static let placeholder = Self(rawValue: 8)
    public static let video = Self(rawValue: 16)
    public static let videoTexture = Self(rawValue: 32)
}

public enum TexFormat: Int32, Sendable, CaseIterable {
    case rgba8888 = 0, rgb888 = 1, rgb565 = 2, dxt5 = 4, dxt3 = 6, dxt1 = 7, rg88 = 8, r8 = 9
    case rg16F = 10, r16F = 11, bc7 = 12, rgb10a2 = 13, rgba16F = 14, rgb16F = 15

    var blockSize: Int {
        switch self { case .dxt1, .dxt3, .dxt5, .bc7: 4; default: 1 }
    }
    var bytesPerBlock: Int {
        switch self {
        case .rgba8888, .rg16F, .rgb10a2: 4
        case .rgb888: 3
        case .rg88, .r16F, .rgb565: 2
        case .rgb16F: 6
        case .r8: 1
        case .dxt1, .rgba16F: 8
        case .dxt3, .dxt5, .bc7: 16
        }
    }
    func rowBytes(_ width: Int) -> Int { (width + blockSize - 1) / blockSize * bytesPerBlock }
    func byteCount(_ width: Int, _ height: Int) -> Int {
        rowBytes(width) * ((height + blockSize - 1) / blockSize)
    }
}

public struct TexMipmap: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let data: Data
    public init(width: Int, height: Int, data: Data) {
        self.width = width
        self.height = height
        self.data = data
    }
}

public struct TexFrame: Sendable {
    public let imageId: Int
    public let frameTime: Float
    public let origin: SIMD2<Float>
    public let widthAxis: SIMD2<Float>
    public let heightAxis: SIMD2<Float>
    public let atlasSize: SIMD2<Int>

    public init(imageId: Int, frameTime: Float, origin: SIMD2<Float>, widthAxis: SIMD2<Float>,
                heightAxis: SIMD2<Float>, atlasSize: SIMD2<Int>) {
        self.imageId = imageId
        self.frameTime = frameTime
        self.origin = origin
        self.widthAxis = widthAxis
        self.heightAxis = heightAxis
        self.atlasSize = atlasSize
    }

    /// Multiply by (u, v, 1). The two independent axes preserve rotated and mirrored tiles.
    public var uvTransform: simd_float3x3 {
        let size = SIMD2<Float>(atlasSize)
        // Wallpaper Engine stores the horizontal axis in units of the sprite width and
        // the vertical axis in units of the sprite height. In particular, both components
        // of widthAxis divide by width (not componentwise by width/height); this matters
        // for rotated and sheared frames.
        return simd_float3x3(columns: (SIMD3(widthAxis / size.x, 0), SIMD3(heightAxis / size.y, 0),
                                       SIMD3(origin / size, 1)))
    }
}

public struct TexSpriteAnimation: Sendable {
    public let version: Int
    public let gifWidth: Int
    public let gifHeight: Int
    public let frames: [TexFrame]
    private let ends: [Double]
    public var duration: Double { ends.last ?? 0 }

    public init(version: Int = 3, gifWidth: Int, gifHeight: Int, frames: [TexFrame]) {
        self.version = version
        self.gifWidth = gifWidth
        self.gifHeight = gifHeight
        self.frames = frames
        var end = 0.0
        ends = frames.map { end += Double($0.frameTime); return end }
    }

    public func sampleFrame(at time: TimeInterval) -> TexFrame? {
        guard time.isFinite, duration > 0 else { return frames.first }
        var phase = time.truncatingRemainder(dividingBy: duration)
        if phase < 0 { phase += duration }
        var low = 0, high = ends.count
        while low < high {
            let mid = (low + high) / 2
            if phase < ends[mid] { high = mid } else { low = mid + 1 }
        }
        return frames[low % frames.count]
    }
}

public struct TexFile: Sendable {
    public let version: Int
    public let containerVersion: Int
    public let flags: TexFlags
    /// Effective GPU format; embedded images are decoded to straight-alpha RGBA8888.
    public let format: TexFormat
    public let sourceFormat: Int32
    public let textureWidth: Int
    public let textureHeight: Int
    public let imageWidth: Int
    public let imageHeight: Int
    public let freeImageFormat: Int32
    public let images: [[TexMipmap]]
    public let animation: TexSpriteAnimation?
    public let embeddedVideoData: Data?
}
