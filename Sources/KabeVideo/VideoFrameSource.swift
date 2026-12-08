import CoreVideo
import Foundation
import KabeCore
import Metal

public enum VideoScalingMode: String, Codable, Sendable, Equatable {
    case fit
    case fill
    case stretch
    case original
}

public enum VideoColorSpace: String, Codable, Sendable, Equatable {
    case automatic
    case sRGB
    case displayP3
    case bt709
    case bt2020
}

public struct VideoPlaybackConfig: Codable, Sendable, Equatable {
    public var loop: Bool
    public var playbackRate: Float
    public var volume: Float
    public var isMuted: Bool
    public var scalingMode: VideoScalingMode
    public var preferredColorSpace: VideoColorSpace
    public var maxFPS: Int

    public init(
        loop: Bool = true,
        playbackRate: Float = 1,
        volume: Float = 1,
        isMuted: Bool = false,
        scalingMode: VideoScalingMode = .fit,
        preferredColorSpace: VideoColorSpace = .automatic,
        maxFPS: Int = 60
    ) {
        self.loop = loop
        self.playbackRate = playbackRate
        self.volume = volume
        self.isMuted = isMuted
        self.scalingMode = scalingMode
        self.preferredColorSpace = preferredColorSpace
        self.maxFPS = max(1, maxFPS)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            loop: try container.decodeIfPresent(Bool.self, forKey: .loop) ?? true,
            playbackRate: try container.decodeIfPresent(Float.self, forKey: .playbackRate) ?? 1,
            volume: try container.decodeIfPresent(Float.self, forKey: .volume) ?? 1,
            isMuted: try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false,
            scalingMode: try container.decodeIfPresent(VideoScalingMode.self, forKey: .scalingMode) ?? .fit,
            preferredColorSpace: try container.decodeIfPresent(VideoColorSpace.self, forKey: .preferredColorSpace) ?? .automatic,
            maxFPS: try container.decodeIfPresent(Int.self, forKey: .maxFPS) ?? 60
        )
    }
}

public enum VideoPlayerState: Equatable, Sendable {
    case idle
    case ready
    case playing
    case paused
    case stopped
    case failed(String)
}

public struct VideoTexturePlanes: @unchecked Sendable {
    public let bgra: (any MTLTexture)?
    public let y: (any MTLTexture)?
    public let cbcr: (any MTLTexture)?
    public let isFullRange: Bool

    public init(
        bgra: (any MTLTexture)? = nil,
        y: (any MTLTexture)? = nil,
        cbcr: (any MTLTexture)? = nil,
        isFullRange: Bool = false
    ) {
        self.bgra = bgra
        self.y = y
        self.cbcr = cbcr
        self.isFullRange = isFullRange
    }
}

public struct VideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let metalTexture: (any MTLTexture)?
    public let texturePlanes: VideoTexturePlanes?
    public let presentationTime: TimeInterval
    public let size: CGSize

    public init(
        pixelBuffer: CVPixelBuffer,
        metalTexture: (any MTLTexture)?,
        presentationTime: TimeInterval,
        size: CGSize,
        texturePlanes: VideoTexturePlanes? = nil
    ) {
        self.pixelBuffer = pixelBuffer
        self.metalTexture = metalTexture
        self.presentationTime = presentationTime
        self.size = size
        self.texturePlanes = texturePlanes
    }
}

public protocol VideoFrameSource: AnyObject, Sendable {
    var configuration: VideoPlaybackConfig { get }
    var state: VideoPlayerState { get }
    var latestFrame: VideoFrame? { get }
    var onFrame: (@Sendable (VideoFrame) -> Void)? { get set }
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get }
    var isPlaying: Bool { get }
    var playbackRate: Float { get set }
    var volume: Float { get set }

    func load(url: URL) throws
    func play() throws
    func pause()
    func resume() throws
    func stop()
    func seek(to seconds: TimeInterval)
}

public extension VideoFrameSource {
    var duration: TimeInterval { 0 }
    var currentTime: TimeInterval { latestFrame?.presentationTime ?? 0 }
    var isPlaying: Bool { state == .playing }
    var playbackRate: Float {
        get { configuration.playbackRate }
        set {}
    }
    var volume: Float {
        get { configuration.volume }
        set {}
    }
}

public final class MetalTextureConverter: @unchecked Sendable {
    private let lock = NSLock()
    private let device: any MTLDevice
    private var textureCache: CVMetalTextureCache?

    public convenience init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw KabeError.metalUnavailable
        }
        try self.init(device: device)
    }

    public init(device: any MTLDevice) throws {
        self.device = device
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw KabeError.metalUnavailable
        }
        textureCache = cache
    }

    deinit {
        if let textureCache {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    public var metalDevice: any MTLDevice {
        device
    }

    public func makeTexture(from pixelBuffer: CVPixelBuffer) -> (any MTLTexture)? {
        lock.lock()
        defer { lock.unlock() }
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch pixelFormat {
        case kCVPixelFormatType_32BGRA:
            return makePlaneTextureLocked(
                pixelBuffer,
                plane: 0,
                pixelFormat: .bgra8Unorm,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer)
            )
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return makePlaneTextureLocked(
                pixelBuffer,
                plane: 0,
                pixelFormat: .r8Unorm,
                width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 0),
                height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            )
        default:
            return nil
        }
    }

    public func makeTexturePlanes(from pixelBuffer: CVPixelBuffer) -> VideoTexturePlanes? {
        lock.lock()
        defer { lock.unlock() }
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch pixelFormat {
        case kCVPixelFormatType_32BGRA:
            guard let texture = makePlaneTextureLocked(
                pixelBuffer,
                plane: 0,
                pixelFormat: .bgra8Unorm,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer)
            ) else { return nil }
            return VideoTexturePlanes(bgra: texture)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
                  let yTexture = makePlaneTextureLocked(
                      pixelBuffer,
                      plane: 0,
                      pixelFormat: .r8Unorm,
                      width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 0),
                      height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                  ),
                  let cbcrTexture = makePlaneTextureLocked(
                      pixelBuffer,
                      plane: 1,
                      pixelFormat: .rg8Unorm,
                      width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 1),
                      height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
                  ) else { return nil }
            return VideoTexturePlanes(
                y: yTexture,
                cbcr: cbcrTexture,
                isFullRange: pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            )
        default:
            return nil
        }
    }

    public func flush() {
        lock.lock()
        if let textureCache {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        lock.unlock()
    }

    private func makePlaneTextureLocked(
        _ pixelBuffer: CVPixelBuffer,
        plane: Int,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int
    ) -> (any MTLTexture)? {
        guard width > 0, height > 0, let textureCache else { return nil }
        var metalTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            textureCache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            plane,
            &metalTexture
        )
        guard status == kCVReturnSuccess, let metalTexture else { return nil }
        return CVMetalTextureGetTexture(metalTexture)
    }
}
