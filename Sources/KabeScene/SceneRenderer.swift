import Foundation
import KabeAssets
import KabeAudio
import KabeCore
import KabeScript
import KabeShader
import Metal
import QuartzCore
import simd

/// Frame state and the synchronous SceneScript VM share one executor. The texture
/// overload only encodes work; the drawable overload also presents and commits.
@MainActor public final class SceneRenderer {
    public let document: SceneDocument
    public let device: any MTLDevice
    public var aspectMode: SceneAspectMode = .cover
    public private(set) var resolutionScale: Float = 1
    let bridge: SceneScriptBridge
    let assets: SceneResources
    let gpu: SceneGPU
    private let pool = SceneTargetPool()
    var camera = SceneCamera()
    var frame = SceneFrameUniforms()
    var elapsed: Double = 0
    var textureClocks: [Int: (name: String, time: Double, index: Int)] = [:]
    var particles: [Int: SceneParticleSystem] = [:]
    var texts: [Int: SceneTextRenderer] = [:]
    private let soundEnabled: Bool
    private(set) var sounds: [Int: SceneSoundEngine] = [:]
    private var soundDefinitions: [Int: SceneFields] = [:]
    private var soundPlaying = Set<Int>()
    private var children: [Int: [SceneLayer]] = [:], roots: [SceneLayer] = []
    private var topologyRevision: UInt64 = 0
    private var leftDown = false
    private var pointerDirty = false

    public init(
        vfs: any VirtualFileSystem, scenePath: String? = nil, device: any MTLDevice,
        soundEnabled: Bool = true, userProperties: [String: UserPropertyValue] = [:]
    ) async throws {
        let project = try vfs.exists("project.json") ? WallpaperProject(data: vfs.readData("project.json")) : nil
        let path = scenePath ?? project?.file ?? "scene.json"
        document = try SceneDocument(vfs: vfs, path: path)
        self.device = device; self.soundEnabled = soundEnabled
        let defaults = project.map { UserPropertySet(project: $0).effectiveValues } ?? [:]
        bridge = try SceneScriptBridge(document, users: defaults.merging(userProperties) { _, new in new })
        assets = SceneResources(device: device, vfs: vfs, bridge: bridge)
        gpu = try SceneGPU(device: device, vfs: assets.vfs)
        try bridge.bindScene(vfs: assets.vfs)
        try organizeLayers()
        for name in ["#blend", "passthrough", "genericimage2"] {
            try await gpu.prepare(.init(shader: name))
        }
        for layer in bridge.layers {
            var material = layer.bag["material"]?.text, fallback = "genericimage2", meshPasses: [ScenePass]? = nil
            if [.image, .fullscreen, .model].contains(layer.kind) {
                let image = try assets.imageSource(layer)
                material = image.material
                if let model = image.model {
                    layer.installTracks(
                        model.animations.enumerated().map { index, clip in
                            [
                                "name": .string(clip.name), "animation": .number(Double(clip.id)),
                                "framecount": .number(Double(clip.frameCount)), "visible": .bool(index == 0)
                            ]
                        })
                    meshPasses = try model.meshes.flatMap { try assets.meshPasses($0, material: material, layer: layer) }
                }
                if layer.kind == .fullscreen { fallback = "passthrough" }
            } else if layer.kind == .particle {
                fallback = "genericparticle"
                if let path = layer.bag["particle"]?.text {
                    let definition = try assets.json(path, layer: layer)
                    material = material ?? definition["material"]?.text
                }
            }
            for pass in try meshPasses ?? assets.passes(material: material, defaultShader: fallback, layer: layer) {
                try await gpu.prepare(pass)
            }
            for effect in layer.effects {
                for pass in try assets.effects(effect, layer: layer) { try await gpu.prepare(pass) }
            }
        }
    }
    private func organizeLayers() throws {
        try bridge.linkParents()
        children.removeAll(); roots.removeAll()
        var owner: [Int: Int] = [:]
        for l in bridge.layers {
            var next = l.parent.withLock { $0 }
            while let p = next {
                if p.kind == .composition { owner[l.id] = p.id; break }
                next = p.parent.withLock { $0 }
            }
        }
        for l in bridge.layers {
            if let parent = owner[l.id] {
                children[parent, default: []].append(l)
            } else {
                roots.append(l)
            }
        }
        topologyRevision = bridge.layers.reduce(0) { $0 &+ $1.bag.topologyRevision }
    }

    public func updateUserProperties(_ values: [String: UserPropertyValue]) { bridge.updateUsers(values) }
    /// Both axes are normalized; (0, 0) is the lower-left corner of the viewport.
    public func updatePointer(normalized: SIMD2<Float>, leftDown: Bool) {
        guard normalized.x.isFinite, normalized.y.isFinite else { return }
        frame.pointer = simd_clamp(normalized, .zero, .one); self.leftDown = leftDown; pointerDirty = true
    }
    public func updateAudioSpectrum(_ snapshot: AudioSpectrumSnapshot) {
        frame.audio = snapshot; bridge.engine?.updateAudioSpectrum(snapshot)
    }
    private var isPaused = false
    private var isMuted = false
    public func setResolutionScale(_ scale: Float) { if scale.isFinite { resolutionScale = min(1, max(0.1, scale)) } }
    public func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        assets.setVideosPaused(paused)
        for engine in sounds.values {
            if paused { engine.pause() } else if soundPlaying.contains(where: { sounds[$0] === engine }) { try? engine.play() }
        }
    }
    public func setMuted(_ muted: Bool) {
        isMuted = muted
        for engine in sounds.values { engine.isMuted = muted }
    }
    public func particleCount(layerID: Int) -> Int { particles[layerID]?.count ?? 0 }

    public func render(to drawable: any CAMetalDrawable, commandQueue: any MTLCommandQueue, deltaTime: Double) throws {
        guard let commands = commandQueue.makeCommandBuffer() else { throw KabeError.metalUnavailable }
        try render(to: drawable.texture, commandBuffer: commands, deltaTime: deltaTime)
        commands.present(drawable); commands.commit()
    }
    public func render(to targetTexture: any MTLTexture, commandBuffer: any MTLCommandBuffer, deltaTime: Double) throws {
        guard deltaTime.isFinite, deltaTime >= 0, deltaTime <= Double(Float.greatestFiniteMagnitude),
            targetTexture.device.registryID == device.registryID, commandBuffer.device.registryID == device.registryID,
            targetTexture.sampleCount == 1
        else { throw KabeError.invalidFormat("Invalid render target or frame time") }
        elapsed += deltaTime
        let viewport = SIMD2<Float>(Float(targetTexture.width), Float(targetTexture.height))
        let w = max(1, Int(viewport.x * resolutionScale)), h = max(1, Int(viewport.y * resolutionScale))
        frame.screen = [Float(w), Float(h)]; frame.time = Float(elapsed); frame.dt = Float(deltaTime)
        let now = Date().timeIntervalSince1970
        frame.daytime = Float((now + Double(TimeZone.current.secondsFromGMT())).truncatingRemainder(dividingBy: 86400) / 86400)
        func updateCamera(_ dt: Double) {
            camera.update(
                state: bridge.sceneState(), general: bridge.general.fields, viewport: viewport,
                pointer: frame.pointer, mode: aspectMode, time: elapsed, dt: dt)
        }
        updateCamera(deltaTime)
        let input = ScriptInputState(
            cursorWorldPosition: SIMD3(camera.worldPointer(frame.pointer)),
            cursorScreenPosition: SIMD2(frame.pointer * viewport), cursorLeftDown: leftDown)
        let wasDown = bridge.input.cursorLeftDown
        bridge.input = input
        bridge.engine?.setScreenResolution(SIMD2(viewport), canvasSize: SIMD2(camera.canvas))
        if pointerDirty {
            let event = ScriptCursorEvent(worldPosition: input.cursorWorldPosition, screenPosition: input.cursorScreenPosition)
            bridge.engine?.dispatchCursorMove(event)
            if leftDown != wasDown {
                if leftDown { bridge.engine?.dispatchCursorDown(event) } else { bridge.engine?.dispatchCursorUp(event) }
            }
            pointerDirty = false
        }
        bridge.tick(deltaTime)
        if topologyRevision != bridge.layers.reduce(0, { $0 &+ $1.bag.topologyRevision }) { try organizeLayers() }
        if bridge.engine != nil { updateCamera(0) }
        frame.view = camera.view; frame.projection = camera.projection
        let graph = SceneRenderGraph(
            commands: commandBuffer, gpu: gpu, assets: assets, pool: pool, width: w, height: h, globals: frame)
        let state = bridge.sceneState(), c = state.clearColor
        var dest = try graph.take()
        try graph.clear(dest, MTLClearColorMake(c.x, c.y, c.z, state.clearEnabled ? 1 : 0))
        var transforms: [Int: simd_float4x4] = [:]
        func world(_ l: SceneLayer) -> simd_float4x4 {
            if let m = transforms[l.id] { return m }
            let p = l.parent.withLock { $0 }, local = camera.localTransform(l)
            let m = p.map { world($0) * local } ?? local
            transforms[l.id] = m
            return m
        }
        var audible = Set<Int>()
        func drawLayers(_ layers: [SceneLayer], _ dest: inout any MTLTexture) throws {
            for l in layers where l.visible {
                var ancestor = l.parent.withLock { $0 }
                while let p = ancestor, p.visible { ancestor = p.parent.withLock { $0 } }
                if ancestor != nil { continue }
                if l.kind == .sound {
                    if soundEnabled && l.isPlaying { try sound(l); audible.insert(l.id) }
                    continue
                }
                if l.kind == .light || l.kind == .group { continue }
                var source = try graph.take(), blend = l.bag.get("blending", "normal")
                var filtered = false
                if l.kind == .composition {
                    try graph.clear(source)
                    try drawLayers(children[l.id] ?? [], &source)
                } else {
                    filtered = try drawLayer(l, world: world(l), source: &source, background: dest, blend: &blend, graph: graph)
                }
                if !filtered { source = try graph.effects(l, source: source, background: dest) }
                blend = l.bag.get("colorBlendMode", l.bag.get("colorblendmode", blend))
                dest = try graph.composite(l, over: dest, source: source, blend: blend)
            }
        }
        try drawLayers(roots, &dest)
        for id in soundPlaying.subtracting(audible) { sounds[id]?.pause() }
        soundPlaying = audible
        if state.bloom {
            try graph.bloom(
                source: dest, target: targetTexture, strength: state.bloomStrength,
                threshold: state.bloomThreshold, tint: bridge.general["bloomtint"] ?? .string("1 1 1"))
        } else {
            try graph.draw(.init(shader: "passthrough"), to: targetTexture, inputs: [0: SceneTexture(dest)])
        }
        graph.give(dest); graph.finish()
        frame.last = frame.pointer
    }

    private func sound(_ layer: SceneLayer) throws {
        let engine: SceneSoundEngine
        let settings = layer.bag.fields.filter { ["sound", "playbackmode", "mintime", "maxtime"].contains($0.key) }
        if let current = sounds[layer.id], soundDefinitions[layer.id] == settings {
            engine = current
        } else {
            sounds[layer.id]?.stop()
            soundPlaying.remove(layer.id)
            engine = SceneSoundEngine()
            let raw = layer.bag["sound"] ?? .null, paths = raw.list.isEmpty ? [raw] : raw.list
            let mode: SceneSoundPlaybackMode
            switch layer.bag.get("playbackmode", "loop") {
            case "random":
                mode = .random(minimumInterval: layer.bag.get("mintime", 1.0), maximumInterval: layer.bag.get("maxtime", 5.0))
            case "single": mode = .single
            default: mode = .loop
            }
            for (i, v) in paths.enumerated() {
                guard let path = v.text ?? v.fields["file"]?.text else { continue }
                try engine.loadTrack(
                    id: "\(i)", data: assets.vfs.readData(path), fileExtension: (path as NSString).pathExtension,
                    mode: mode, volume: v.fields.get("volume", Float(1)))
            }
            sounds[layer.id] = engine; soundDefinitions[layer.id] = settings
        }
        engine.masterVolume = Float(layer.volume)
        engine.isMuted = isMuted
        if !isPaused, !soundPlaying.contains(layer.id) { try engine.play() }
    }
}
