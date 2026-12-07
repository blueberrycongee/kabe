import AppKit
import Foundation
import KabeCore
import KabeVideo
import Metal
import MetalKit

private struct VideoRenderUniforms {
    var scaleX: Float
    var scaleY: Float
    var useYCbCr: Float
    var isFullRange: Float
    var hasBGRA: Float
    var padding0: Float
    var padding1: Float
    var padding2: Float
}

@MainActor
private final class VideoMetalView: MTKView {
    private(set) var pipelineState: (any MTLRenderPipelineState)?
    private let commandQueue: (any MTLCommandQueue)?
    private let dummyTexture: (any MTLTexture)?
    private(set) var shaderCompilationError: String?

    var scalingMode: VideoScalingMode = .fit
    private var currentFrame: VideoFrame?

    override init(frame frameRect: CGRect, device: (any MTLDevice)?) {
        commandQueue = device?.makeCommandQueue()
        if let device {
            dummyTexture = VideoMetalView.makeDummyTexture(device: device)
        } else {
            dummyTexture = nil
        }
        super.init(frame: frameRect, device: device)
        framebufferOnly = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        preferredFramesPerSecond = 60
        enableSetNeedsDisplay = false
        isPaused = false
        compilePipeline()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isOpaque: Bool { false }

    func updateFrame(_ frame: VideoFrame) {
        currentFrame = frame
    }

    func clearFrame() {
        currentFrame = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isPaused,
              let commandQueue,
              let pipelineState,
              let renderPassDescriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            super.draw(dirtyRect)
            return
        }

        encoder.setRenderPipelineState(pipelineState)
        let frame = currentFrame
        let planes = frame?.texturePlanes
        let bgraTexture = planes?.bgra ?? frame?.metalTexture ?? dummyTexture
        let yTexture = planes?.y ?? dummyTexture
        let cbcrTexture = planes?.cbcr ?? dummyTexture
        let usesYCbCr = planes?.y != nil && planes?.cbcr != nil
        let hasBGRA = bgraTexture !== dummyTexture

        var uniforms = VideoRenderUniforms(
            scaleX: 1,
            scaleY: 1,
            useYCbCr: usesYCbCr ? 1 : 0,
            isFullRange: planes?.isFullRange == true ? 1 : 0,
            hasBGRA: hasBGRA ? 1 : 0,
            padding0: 0,
            padding1: 0,
            padding2: 0
        )
        applyAspectScale(frame: frame, uniforms: &uniforms)

        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(bgraTexture, index: 0)
        encoder.setFragmentTexture(yTexture, index: 1)
        encoder.setFragmentTexture(cbcrTexture, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func applyAspectScale(frame: VideoFrame?, uniforms: inout VideoRenderUniforms) {
        guard let frame, drawableSize.width > 0, drawableSize.height > 0, frame.size.width > 0, frame.size.height > 0 else { return }
        let viewAspect = Float(drawableSize.width / drawableSize.height)
        let videoAspect = Float(frame.size.width / frame.size.height)
        guard viewAspect.isFinite, videoAspect.isFinite, viewAspect > 0, videoAspect > 0 else { return }
        switch scalingMode {
        case .fit:
            uniforms.scaleX = min(1, videoAspect / viewAspect)
            uniforms.scaleY = min(1, viewAspect / videoAspect)
        case .fill:
            uniforms.scaleX = max(1, videoAspect / viewAspect)
            uniforms.scaleY = max(1, viewAspect / videoAspect)
        case .stretch:
            uniforms.scaleX = 1
            uniforms.scaleY = 1
        case .original:
            uniforms.scaleX = max(0, Float(frame.size.width / drawableSize.width))
            uniforms.scaleY = max(0, Float(frame.size.height / drawableSize.height))
        }
    }

    private func compilePipeline() {
        guard let device else { return }
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "kabeVideoVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "kabeVideoFragment")
            descriptor.colorAttachments[0].pixelFormat = colorPixelFormat
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            shaderCompilationError = error.localizedDescription
        }
    }

    private static func makeDummyTexture(device: any MTLDevice) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var black: [UInt8] = [0, 0, 0, 255]
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &black, bytesPerRow: 4)
        return texture
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VideoUniforms {
        float scaleX;
        float scaleY;
        float useYCbCr;
        float isFullRange;
        float hasBGRA;
        float padding0;
        float padding1;
        float padding2;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut kabeVideoVertex(uint vertexID [[vertex_id]], constant VideoUniforms &uniforms [[buffer(0)]]) {
        float2 position;
        float2 uv;
        if (vertexID == 0) {
            position = float2(-1.0, -1.0);
            uv = float2(0.0, 1.0);
        } else if (vertexID == 1) {
            position = float2(3.0, -1.0);
            uv = float2(2.0, 1.0);
        } else {
            position = float2(-1.0, 3.0);
            uv = float2(0.0, -1.0);
        }
        position.x *= uniforms.scaleX;
        position.y *= uniforms.scaleY;
        VertexOut out;
        out.position = float4(position, 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    fragment float4 kabeVideoFragment(
        VertexOut in [[stage_in]],
        constant VideoUniforms &uniforms [[buffer(0)]],
        texture2d<float> bgraTexture [[texture(0)]],
        texture2d<float> yTexture [[texture(1)]],
        texture2d<float> cbcrTexture [[texture(2)]]
    ) {
        constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
        if (uniforms.useYCbCr > 0.5) {
            float y = yTexture.sample(linearSampler, in.uv).r;
            float2 cbcr = cbcrTexture.sample(linearSampler, in.uv).rg;
            if (uniforms.isFullRange > 0.5) {
                // BT.709 full range.
                float u = cbcr.x - 0.5;
                float v = cbcr.y - 0.5;
                float r = y + 1.5748 * v;
                float g = y - 0.1873 * u - 0.4681 * v;
                float b = y + 1.8556 * u;
                return float4(r, g, b, 1.0);
            }
            // BT.709 video range.
            float yy = (y - 16.0 / 255.0) * (255.0 / 219.0);
            float u = (cbcr.x - 0.5) * (255.0 / 224.0);
            float v = (cbcr.y - 0.5) * (255.0 / 224.0);
            float r = yy + 1.5748 * v;
            float g = yy - 0.1873 * u - 0.4681 * v;
            float b = yy + 1.8556 * u;
            return float4(r, g, b, 1.0);
        }
        if (uniforms.hasBGRA > 0.5) {
            return bgraTexture.sample(linearSampler, in.uv);
        }
        return float4(0.0, 0.0, 0.0, 0.0);
    }
    """
}

/// Hardware-decoded video wallpaper surface backed by `VideoWallpaperController` and Metal.
/// Frame textures produced through `CVMetalTextureCache` are bound directly; no pixel copy is
/// performed. Pause cancels both video decode callbacks and MTKView display-link rendering.
@MainActor
public final class VideoDesktopRenderer: DesktopSurfaceRenderer {
    public let controller: VideoWallpaperController
    public let view: NSView

    private let metalView: VideoMetalView?
    private var paused = false
    private var hasLoadedVideo = false
    private var targetFPS = 60

    public init(
        frame: CGRect = .zero,
        configuration: VideoPlaybackConfig = VideoPlaybackConfig(),
        ffmpegPath: String? = nil
    ) {
        controller = VideoWallpaperController(configuration: configuration, ffmpegPath: ffmpegPath)
        if let device = MTLCreateSystemDefaultDevice() {
            let metalView = VideoMetalView(frame: frame, device: device)
            self.metalView = metalView
            self.view = metalView
        } else {
            metalView = nil
            view = NSView(frame: frame)
        }
        controller.onFrame = { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.metalView?.updateFrame(frame)
            }
        }
    }

    public var shaderCompilationError: String? {
        metalView?.shaderCompilationError
    }

    public var isPaused: Bool { paused }

    public func load(url: URL, autoPlay: Bool = true) throws {
        try controller.load(url: url)
        hasLoadedVideo = true
        if autoPlay, !paused {
            try controller.play()
        }
    }

    public func load(data: Data, fileExtension: String, autoPlay: Bool = true) throws {
        try controller.load(data: data, fileExtension: fileExtension)
        hasLoadedVideo = true
        if autoPlay, !paused {
            try controller.play()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard self.paused != paused else { return }
        self.paused = paused
        if paused {
            controller.pause()
            metalView?.isPaused = true
            metalView?.enableSetNeedsDisplay = true
        } else {
            metalView?.enableSetNeedsDisplay = false
            metalView?.isPaused = false
            if hasLoadedVideo {
                try? controller.resume()
            }
        }
    }

    public func setTargetFPS(_ fps: Int) {
        targetFPS = max(1, fps)
        metalView?.preferredFramesPerSecond = targetFPS
    }

    public func updateUserProperties(_ properties: [String: UserPropertyValue]) {
        // Video wallpapers do not consume Wallpaper Engine web/scene user properties.
    }

    public func updatePointer(normalized: CGPoint, leftDown: Bool) {
        // Video playback is not pointer-reactive; the method intentionally costs nothing.
    }

    public func updateAudioSpectrum(_ spectrum: AudioSpectrumSnapshot) {
        // Plain video wallpapers are not audio-reactive. Scene renderers consume this hook.
    }

    public func setMuted(_ muted: Bool) {
        var configuration = controller.configuration
        configuration.isMuted = muted
        controller.updateConfiguration(configuration)
    }

    public func teardown() {
        controller.onFrame = nil
        controller.stop()
        metalView?.clearFrame()
        metalView?.isPaused = true
        metalView?.enableSetNeedsDisplay = true
        view.removeFromSuperview()
    }
}
