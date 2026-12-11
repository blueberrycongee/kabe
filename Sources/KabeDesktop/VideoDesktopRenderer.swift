import AppKit
import Foundation
import KabeCore
import KabeVideo
@preconcurrency import Metal
@preconcurrency import MetalKit
@preconcurrency import QuartzCore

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
    private let inFlightSemaphore = DispatchSemaphore(value: 2)
    private(set) var shaderCompilationError: String?
    private(set) var redrawRequestCount = 0

    var scalingMode: VideoScalingMode = .fill {
        didSet {
            if scalingMode != oldValue {
                requestRedraw()
            }
        }
    }
    private var currentFrame: VideoFrame?
    private var redrawPending = false
    private var redrawSuppressed = false
    private var hasCompletedInitialization = false

    init(frame frameRect: CGRect, device: (any MTLDevice)?, scalingMode: VideoScalingMode = .fill) {
        self.scalingMode = scalingMode
        commandQueue = device?.makeCommandQueue()
        if let device {
            dummyTexture = VideoMetalView.makeDummyTexture(device: device)
        } else {
            dummyTexture = nil
        }
        super.init(frame: frameRect, device: device)
        framebufferOnly = true
        layer?.isOpaque = true
        layer?.backgroundColor = NSColor.black.cgColor
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 2
            metalLayer.allowsNextDrawableTimeout = true
        }
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        preferredFramesPerSecond = 60
        enableSetNeedsDisplay = true
        isPaused = true
        compilePipeline()
        hasCompletedInitialization = true
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isOpaque: Bool { true }

    var hasPendingRedraw: Bool {
        redrawPending
    }

    func updateFrame(_ frame: VideoFrame) {
        currentFrame = frame
        requestRedraw()
    }

    func clearFrame() {
        currentFrame = nil
    }

    func setRedrawSuppressed(_ suppressed: Bool) {
        guard redrawSuppressed != suppressed else { return }
        redrawSuppressed = suppressed
        if !suppressed {
            requestRedraw()
        }
    }

    func teardownView() {
        redrawSuppressed = true
        redrawPending = false
        currentFrame = nil
        releaseDrawables()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestRedraw()
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        requestRedraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        requestRedraw()
    }

    private func requestRedraw() {
        guard hasCompletedInitialization, !redrawSuppressed, !redrawPending else { return }
        redrawPending = true
        redrawRequestCount += 1
        setNeedsDisplay(bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        redrawPending = false
        guard inFlightSemaphore.wait(timeout: .now()) == .success else { return }
        autoreleasepool {
            guard let commandQueue,
                  let pipelineState,
                  let metalLayer = layer as? CAMetalLayer else {
                inFlightSemaphore.signal()
                return
            }
            if drawableSize.width >= 1, drawableSize.height >= 1, metalLayer.drawableSize != drawableSize {
                metalLayer.drawableSize = drawableSize
            }
            guard let drawable = metalLayer.nextDrawable(),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                inFlightSemaphore.signal()
                return
            }
            let renderPassDescriptor = MTLRenderPassDescriptor()
            renderPassDescriptor.colorAttachments[0].texture = drawable.texture
            renderPassDescriptor.colorAttachments[0].loadAction = .clear
            renderPassDescriptor.colorAttachments[0].storeAction = .store
            renderPassDescriptor.colorAttachments[0].clearColor = clearColor
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
                inFlightSemaphore.signal()
                return
            }
            let semaphore = inFlightSemaphore
            commandBuffer.addCompletedHandler { _ in
                semaphore.signal()
            }

            encoder.setRenderPipelineState(pipelineState)
            encodeVideoPass(encoder: encoder, frame: currentFrame, targetSize: CGSize(width: drawable.texture.width, height: drawable.texture.height))
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    func renderOffscreenForTesting(frame: VideoFrame, into targetTexture: any MTLTexture) -> Bool {
        guard let commandQueue, let pipelineState,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = targetTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].storeAction = .store
        renderPassDescriptor.colorAttachments[0].clearColor = clearColor
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else { return false }
        encoder.setRenderPipelineState(pipelineState)
        encodeVideoPass(encoder: encoder, frame: frame, targetSize: CGSize(width: targetTexture.width, height: targetTexture.height))
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return commandBuffer.status == .completed
    }

    private func encodeVideoPass(encoder: any MTLRenderCommandEncoder, frame: VideoFrame?, targetSize: CGSize) {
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
        applyAspectScale(frame: frame, targetSize: targetSize, uniforms: &uniforms)

        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(bgraTexture, index: 0)
        encoder.setFragmentTexture(yTexture, index: 1)
        encoder.setFragmentTexture(cbcrTexture, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func applyAspectScale(frame: VideoFrame?, targetSize: CGSize, uniforms: inout VideoRenderUniforms) {
        guard let frame, targetSize.width > 0, targetSize.height > 0, frame.size.width > 0, frame.size.height > 0 else { return }
        let viewAspect = Float(targetSize.width / targetSize.height)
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
            uniforms.scaleX = max(0, Float(frame.size.width / targetSize.width))
            uniforms.scaleY = max(0, Float(frame.size.height / targetSize.height))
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
            position = float2(1.0, -1.0);
            uv = float2(1.0, 1.0);
        } else if (vertexID == 2) {
            position = float2(-1.0, 1.0);
            uv = float2(0.0, 0.0);
        } else {
            position = float2(1.0, 1.0);
            uv = float2(1.0, 0.0);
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
/// performed. The view is demand-driven: it only redraws for newly decoded frames or surface changes.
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
            let metalView = VideoMetalView(frame: frame, device: device, scalingMode: configuration.scalingMode)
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

    var redrawRequestCountForTesting: Int {
        metalView?.redrawRequestCount ?? 0
    }

    var hasPendingRedrawForTesting: Bool {
        metalView?.hasPendingRedraw ?? false
    }

    func renderOffscreenForTesting(frame: VideoFrame, into targetTexture: any MTLTexture) -> Bool {
        metalView?.renderOffscreenForTesting(frame: frame, into: targetTexture) ?? false
    }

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
            metalView?.setRedrawSuppressed(true)
        } else {
            if hasLoadedVideo {
                try? controller.resume()
            }
            metalView?.setRedrawSuppressed(false)
        }
    }

    public func setTargetFPS(_ fps: Int) {
        targetFPS = max(1, fps)
        metalView?.preferredFramesPerSecond = targetFPS
        var configuration = controller.configuration
        configuration.maxFPS = targetFPS
        controller.updateConfiguration(configuration)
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
        metalView?.teardownView()
        view.removeFromSuperview()
    }
}
