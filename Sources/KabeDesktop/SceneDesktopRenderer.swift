import AppKit
import KabeCore
import KabeScene
@preconcurrency import MetalKit
import OSLog
@preconcurrency import QuartzCore

private struct VFSSourceMount: VFSMount {
    let source: any VirtualFileSystem
    let mountName = "wallpaper"
    func exists(_ path: String) -> Bool { source.exists(path) }
    func readData(_ path: String) throws -> Data { try source.readData(path) }
    func listFiles(prefix: String) -> [String] { source.listFiles(prefix: prefix) }
}

extension WallpaperResourceProvider {
    public func makeRuntimeVFS(assetsPath: URL? = nil) throws -> any VirtualFileSystem {
        let scanner = WorkshopScanner(workshopRoots: [], assetsPaths: [])
        // SceneResources wraps this VFS in BuiltinAssetsProvider as its final fallback.
        let vfs: CompositeVFS
        switch self {
        case .directory(let directory):
            vfs = try scanner.makeRuntimeVFS(wallpaperDirectory: directory)
        case .vfs(let source):
            vfs = CompositeVFS(mounts: [VFSSourceMount(source: source)])
        }
        let discovery = WorkshopScanner(workshopRoots: [], assetsPaths: assetsPath.map { [$0] })
        if let assets = discovery.firstAvailableAssetsPath() ?? assetsPath,
           (try? assets.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            vfs.addMount(try DirectoryVFSMount(rootURL: assets, mountName: "assets"))
        }
        return vfs
    }
}

@MainActor
private final class SceneMetalView: MTKView {
    var resolutionScale: CGFloat = 1
    var displayScale: CGFloat = 1

    private static let maxRenderWidth: CGFloat = 1920

    func resizeDrawable() {
        let backing = window?.backingScaleFactor ?? displayScale
        let rawWidth = bounds.width * backing
        let capScale = rawWidth > Self.maxRenderWidth ? (Self.maxRenderWidth / rawWidth) : 1.0
        let scale = backing * resolutionScale * capScale
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()),
                          height: max(1, (bounds.height * scale).rounded()))
        if drawableSize != size { drawableSize = size }
        if let metalLayer = layer as? CAMetalLayer, metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
        }
    }

    func nextLayerDrawable() -> (any CAMetalDrawable)? {
        guard let metalLayer = layer as? CAMetalLayer else { return nil }
        if metalLayer.drawableSize != drawableSize, drawableSize.width >= 1, drawableSize.height >= 1 {
            metalLayer.drawableSize = drawableSize
        }
        return metalLayer.nextDrawable()
    }

    var onWindowAttached: (() -> Void)?
    override func layout() { super.layout(); resizeDrawable() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resizeDrawable() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resizeDrawable()
        if window != nil { onWindowAttached?() }
    }
}

private final class SceneDisplayLinkToken: @unchecked Sendable {
    private let lock = NSLock()
    private var displayLink: CADisplayLink?

    init(displayLink: CADisplayLink) {
        self.displayLink = displayLink
    }

    func invalidate() {
        lock.lock()
        let displayLink = self.displayLink
        self.displayLink = nil
        lock.unlock()
        displayLink?.invalidate()
    }
}

@MainActor
private final class SceneDisplayLinkTarget: NSObject {
    weak var owner: SceneDesktopRenderer?

    init(owner: SceneDesktopRenderer) {
        self.owner = owner
    }

    @objc func fire(_ displayLink: CADisplayLink) {
        owner?.displayLinkDidFire(displayLink)
    }
}

@MainActor
public final class SceneDesktopRenderer: NSObject, DesktopSurfaceRenderer, MTKViewDelegate {
    private nonisolated static let log = Logger(subsystem: "dev.blueberrycongee.kabe", category: "scene")
    private let surface: SceneMetalView
    private let telemetry: TelemetryCollector
    private let queue: any MTLCommandQueue
    private var scene: SceneRenderer?
    private var audio: DesktopSceneAudio?
    private var lastFrameTime: CFTimeInterval?
    private var displayLink: CADisplayLink?
    private var displayLinkToken: SceneDisplayLinkToken?
    private var displayLinkTarget: SceneDisplayLinkTarget?
    private var renderingPaused = true
    private var targetFPS = 60
    private let inFlightSemaphore = DispatchSemaphore(value: 2)
    public var view: NSView { surface }

    var isRenderingPaused: Bool { renderingPaused }
    var hasDisplayLink: Bool { displayLink != nil }
    var displayLinkIsPaused: Bool { displayLink?.isPaused ?? true }
    var displayLinkFrameRateRange: CAFrameRateRange? { displayLink?.preferredFrameRateRange }

    deinit {
        displayLinkToken?.invalidate()
    }

    public init(project: WallpaperProject, display: DisplayDescriptor, resourceProvider: WallpaperResourceProvider,
                assetsPath: URL? = nil, telemetry: TelemetryCollector = TelemetryCollector()) async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw KabeError.metalUnavailable
        }
        self.queue = queue
        self.telemetry = telemetry
        let vfs = try await Task.detached(priority: .userInitiated) {
            try resourceProvider.makeRuntimeVFS(assetsPath: assetsPath)
        }.value
        try Task.checkCancellation()
        let defaults = UserPropertySet(project: project).effectiveValues
        let scene = try await SceneRenderer(vfs: vfs, scenePath: project.file, device: device,
                                            soundEnabled: false, userProperties: defaults)
        try Task.checkCancellation()
        self.scene = scene
        audio = try await DesktopSceneAudio.load(document: scene.document, vfs: vfs, properties: defaults)
        surface = SceneMetalView(frame: CGRect(origin: .zero, size: display.frame.size), device: device)
        super.init()
        surface.isPaused = true
        surface.enableSetNeedsDisplay = false
        surface.autoResizeDrawable = false
        if let metalLayer = surface.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 3
            metalLayer.allowsNextDrawableTimeout = true
        }
        surface.displayScale = display.backingScaleFactor
        surface.resizeDrawable()
        surface.delegate = self
        surface.onWindowAttached = { [weak self] in
            self?.handleWindowAttached()
        }
        installDisplayLink()
    }

    private func handleWindowAttached() {
        installDisplayLink()
        presentInitialFrameIfNeeded()
    }

    private func installDisplayLink() {
        displayLinkToken?.invalidate()
        displayLink = nil
        displayLinkToken = nil
        let target = displayLinkTarget ?? SceneDisplayLinkTarget(owner: self)
        displayLinkTarget = target
        let link = surface.displayLink(
            target: target,
            selector: #selector(SceneDisplayLinkTarget.fire(_:))
        )
        link.isPaused = renderingPaused
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkToken = SceneDisplayLinkToken(displayLink: link)
        updateDisplayLinkFrameRate()
    }

    public func setPaused(_ paused: Bool) {
        guard scene != nil, renderingPaused != paused else { return }
        renderingPaused = paused
        if !paused, surface.window != nil {
            // Re-attach the CADisplayLink on resume so display sleep/wake or display-mode
            // resets can never leave the previous display link silently stalled.
            installDisplayLink()
        } else {
            displayLink?.isPaused = paused
        }
        surface.isPaused = true
        lastFrameTime = nil
        scene?.setPaused(paused)
        audio?.setPaused(paused)
    }

    public func setTargetFPS(_ fps: Int) {
        // A zero-FPS policy decision stops the display link via setPaused, not a busy timer.
        guard fps > 0 else { return }
        targetFPS = fps
        updateDisplayLinkFrameRate()
    }

    public func setResolutionScale(_ scale: Float) {
        guard scale.isFinite else { return }
        let clamped = CGFloat(min(1, max(0.1, scale)))
        guard abs(surface.resolutionScale - clamped) > 0.001 else { return }
        surface.resolutionScale = clamped
        surface.resizeDrawable()
        // Redraw one frame immediately even when paused (e.g. while adjusting Settings) so visual clarity updates live.
        if renderingPaused, scene != nil, surface.window != nil {
            autoreleasepool {
                guard let drawable = surface.nextLayerDrawable() else { return }
                let wasPaused = renderingPaused
                renderingPaused = false
                defer { renderingPaused = wasPaused }
                _ = try? renderFrame(to: drawable.texture, presenting: drawable, signalOnComplete: false)
            }
        }
    }

    public func updateUserProperties(_ properties: [String: UserPropertyValue]) {
        scene?.updateUserProperties(properties)
        audio?.updateProperties(properties)
    }

    public func updatePointer(normalized: CGPoint, leftDown: Bool) {
        scene?.updatePointer(normalized: SIMD2(Float(normalized.x), Float(normalized.y)), leftDown: leftDown)
    }

    public func updateAudioSpectrum(_ spectrum: AudioSpectrumSnapshot) { scene?.updateAudioSpectrum(spectrum) }
    public func setMuted(_ muted: Bool) { scene?.setMuted(muted); audio?.setMuted(muted) }
    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func displayLinkDidFire(_ displayLink: CADisplayLink) {
        draw(in: surface)
    }

    private func updateDisplayLinkFrameRate() {
        let rate = Float(max(1, targetFPS))
        surface.preferredFramesPerSecond = targetFPS
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
    }

    private var hasPresentedFrame = false
    var onDrawablePresented: ((Int) -> Void)?

    private func presentInitialFrameIfNeeded() {
        guard !hasPresentedFrame, scene != nil, surface.window != nil else { return }
        surface.resizeDrawable()
        autoreleasepool {
            guard let drawable = surface.nextLayerDrawable() else { return }
            do {
                let wasPaused = renderingPaused
                renderingPaused = false
                defer { renderingPaused = wasPaused }
                if try renderFrame(to: drawable.texture, presenting: drawable, signalOnComplete: false) != nil {
                    hasPresentedFrame = true
                    onDrawablePresented?(drawable.drawableID)
                }
            } catch {
                Self.log.error("Initial scene frame failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func draw(in view: MTKView) {
        guard !renderingPaused else { return }
        if let last = lastFrameTime, targetFPS > 0 {
            let minInterval = (1.0 / Double(targetFPS)) * 0.90
            if CACurrentMediaTime() - last < minInterval { return }
        }
        guard inFlightSemaphore.wait(timeout: .now()) == .success else { return }
        autoreleasepool {
            guard let drawable = surface.nextLayerDrawable() else {
                inFlightSemaphore.signal()
                return
            }
            do {
                if try renderFrame(to: drawable.texture, presenting: drawable, signalOnComplete: true) == nil {
                    inFlightSemaphore.signal()
                } else {
                    onDrawablePresented?(drawable.drawableID)
                }
            } catch {
                inFlightSemaphore.signal()
                Self.log.error("Scene render failed: \(error.localizedDescription, privacy: .public)")
                setPaused(true)
            }
        }
    }

    @discardableResult
    func renderFrame(to target: any MTLTexture, presenting drawable: (any CAMetalDrawable)? = nil,
                     signalOnComplete: Bool = false) throws -> (any MTLCommandBuffer)? {
        guard !renderingPaused, let scene else { return nil }
        let start = CACurrentMediaTime()
        guard let commands = queue.makeCommandBuffer() else { throw KabeError.metalUnavailable }
        let rawDT = lastFrameTime.map { start - $0 } ?? 0
        let clampedDT = min(0.1, max(0, rawDT))
        try scene.render(to: target, commandBuffer: commands, deltaTime: clampedDT)
        lastFrameTime = start
        if let drawable { commands.present(drawable) }
        let semaphore = signalOnComplete ? inFlightSemaphore : nil
        commands.addCompletedHandler { [telemetry] buffer in
            semaphore?.signal()
            if buffer.status == .completed {
                telemetry.recordFrame(startedAt: start, endedAt: CACurrentMediaTime())
            } else {
                Self.log.error("Scene GPU submission failed: \(String(describing: buffer.error), privacy: .public)")
            }
        }
        commands.commit()
        hasPresentedFrame = true
        return commands
    }

    public func teardown() {
        setPaused(true)
        displayLinkToken?.invalidate()
        displayLinkToken = nil
        displayLink = nil
        displayLinkTarget = nil
        surface.delegate = nil
        surface.releaseDrawables()
        audio = nil
        scene?.teardown()
        scene = nil
        surface.removeFromSuperview()
    }
}
