import Foundation
import KabeAssets
import KabeAudio
import KabeCore
import KabeScript
import KabeShader
import KabeVideo
@preconcurrency import Metal
@preconcurrency import QuartzCore
import simd

/// Frame state and the synchronous SceneScript VM share one executor. The texture
/// overload only encodes work; the drawable overload also presents and commits.
@MainActor public final class SceneRenderer {
    public let document: SceneDocument
    public let device: any MTLDevice
    public var aspectMode: SceneAspectMode = .cover
    public private(set) var resolutionScale: Float = 1
    public var runtimeWarnings: [String] { bridge.warnings }
    private var failedLayerRevisions: [Int: UInt64] = [:]
    let bridge: SceneScriptBridge
    let assets: SceneResources
    let gpu: SceneGPU
    private let pool = SceneTargetPool()
    private let bufferPool = SceneTransientBufferPool()
    private let persistentEffectTargets = PersistentEffectTargetStore()
    var camera = SceneCamera()
    var frame = SceneFrameUniforms()
    var elapsed: Double = 0
    var textureClocks: [Int: (name: String, time: Double, index: Int)] = [:]
    var particles: [Int: SceneParticleSystem] = [:]
    var childParticles: [String: SceneParticleSystem] = [:]
    var texts: [Int: SceneTextRenderer] = [:]
    private let soundEnabled: Bool
    private(set) var sounds: [Int: SceneSoundEngine] = [:]
    private var soundDefinitions: [Int: SceneFields] = [:]
    private var soundPlaying = Set<Int>()
    private var children: [Int: [SceneLayer]] = [:], roots: [SceneLayer] = []
    private var topologyRevision: UInt64 = 0
    private var leftDown = false
    private var pointerDirty = false
    private var hasReceivedPointer = false
    private var hoveredLayerID: Int?
    private var pressedLayerID: Int?
    struct EvaluatedPuppetPose {
        let cropOffset: SIMD2<Float>
        let boneWorlds: [simd_float4x4]
        let palette: [simd_float4x4]
        let attachments: [String: MdlAttachment]
    }
    struct DirectImageCacheEntry {
        let assetRevision: UInt64
        let format: UInt
        let pass: ScenePass
        let pipeline: SceneGPU.Pipeline
        let blendPreset: SceneGPU.BlendPreset
        let textureName: String?
        let staticImage: SceneTexture
        let isAnimated: Bool
        let bakeUV: Bool
        let fallbackSize: SIMD2<Float>
        let cropOffset: SIMD2<Float>
        let uvVertices: [KabeShaderVertex]?
    }
    var evaluatedPoses: [Int: EvaluatedPuppetPose] = [:]
    var layerFallbackSizes: [Int: SIMD2<Float>] = [:]
    var directImageCache: [Int: DirectImageCacheEntry] = [:]
    private var transformsScratch: [Int: simd_float4x4] = [:]
    private var audibleScratch = Set<Int>()

    public init(
        vfs: any VirtualFileSystem, scenePath: String? = nil, device: any MTLDevice,
        soundEnabled: Bool = true, userProperties: [String: UserPropertyValue] = [:]
    ) async throws {
        let (project, loadedDocument) = try await Task.detached(priority: .userInitiated) { () -> (WallpaperProject?, SceneDocument) in
            let project = try vfs.exists("project.json") ? WallpaperProject(data: vfs.readData("project.json")) : nil
            let path = scenePath ?? project?.file ?? "scene.json"
            let doc = try SceneDocument(vfs: vfs, path: path)
            return (project, doc)
        }.value
        try Task.checkCancellation()
        document = loadedDocument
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
            try Task.checkCancellation()
            await Task.yield()
            do {
                var material = layer.bag["material"]?.text, fallback = "genericimage2", meshPasses: [ScenePass]? = nil
                var imageDescriptor: SceneFields = [:], imageTexture: String?
                if [.image, .fullscreen, .model].contains(layer.kind) {
                    let image = try assets.imageSource(layer)
                    material = image.material
                    imageDescriptor = image.descriptor
                    imageTexture = image.texture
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
                } else if layer.kind == .text {
                    layerFallbackSizes[layer.id] = [512, 128]
                }
                let preparedPasses = try meshPasses ?? assets.passes(material: material, defaultShader: fallback, layer: layer)
                if [.image, .fullscreen, .model].contains(layer.kind) {
                    if let w = imageDescriptor["width"].flatMap(Float.decodeSceneValue),
                       let h = imageDescriptor["height"].flatMap(Float.decodeSceneValue) {
                        layerFallbackSizes[layer.id] = [w, h]
                    } else if let texName = imageTexture ?? preparedPasses.first?.textures.first?.text,
                              let tex = try? assets.texture(texName) {
                        layerFallbackSizes[layer.id] = tex.logicalSize
                    } else if layer.kind == .image, let tex = try? assets.texture("util/white") {
                        layerFallbackSizes[layer.id] = tex.logicalSize
                    }
                }
                for pass in preparedPasses {
                    try await gpu.prepare(pass)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                bridge.recordWarning(
                    key: "prewarm:layer:\(layer.id)",
                    message: "Layer '\(layer.name)' prewarm skipped: \(error.localizedDescription)")
            }
            for effect in layer.effects {
                do {
                    for pass in try assets.effects(effect, layer: layer) { try await gpu.prepare(pass) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    bridge.recordWarning(
                        key: "prewarm:effect:\(layer.id):\(effect.name)",
                        message: "Effect '\(effect.name)' on '\(layer.name)' prewarm skipped: \(error.localizedDescription)")
                }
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
        topologyRevision = bridge.layerOrderRevision &+ bridge.layers.reduce(0) { $0 &+ $1.bag.topologyRevision }
    }

    public func updateUserProperties(_ values: [String: UserPropertyValue]) { bridge.updateUsers(values) }
    /// Both axes are normalized; (0, 0) is the lower-left corner of the viewport.
    public func updatePointer(normalized: SIMD2<Float>, leftDown: Bool) {
        guard normalized.x.isFinite, normalized.y.isFinite else { return }
        let clamped = simd_clamp(normalized, .zero, .one)
        if !hasReceivedPointer {
            frame.last = clamped
            hasReceivedPointer = true
        }
        frame.pointer = clamped
        frame.pointerState = SIMD4<Float>(clamped.x, 1 - clamped.y, leftDown ? 1 : 0, 0)
        self.leftDown = leftDown
        pointerDirty = true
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
        if paused {
            assets.setVideosPaused(true)
        } else {
            let attachedControllers = bridge.layers.compactMap { layer -> (SceneLayer, VideoWallpaperController)? in
                guard let controller = layer.videoTexture.withLock({ $0?.controller }) else { return nil }
                return (layer, controller)
            }
            if attachedControllers.isEmpty {
                assets.setVideosPaused(false)
            } else {
                for (layer, controller) in attachedControllers {
                    if layer.visible {
                        try? controller.play()
                    } else {
                        controller.pause()
                    }
                }
            }
        }
        for engine in sounds.values {
            if paused { engine.pause() } else if soundPlaying.contains(where: { sounds[$0] === engine }) { try? engine.play() }
        }
    }
    public func setMuted(_ muted: Bool) {
        isMuted = muted
        for engine in sounds.values { engine.isMuted = muted }
    }
    public func teardown() {
        assets.stopVideos()
        for engine in sounds.values { engine.stop() }
        sounds.removeAll()
        soundPlaying.removeAll()
        bridge.teardown()
        particles.removeAll()
        childParticles.removeAll()
        texts.removeAll()
        directImageCache.removeAll()
        persistentEffectTargets.clear()
        pool.clear()
        bufferPool.clear()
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
            if let engine = bridge.engine, engine.hasAnyCursorListeners {
            let event = ScriptCursorEvent(worldPosition: input.cursorWorldPosition, screenPosition: input.cursorScreenPosition)
            let hitID = hitTestLayer(atNormalizedPointer: frame.pointer, interactiveOnly: true)?.id
            if hitID != hoveredLayerID {
                if let oldHover = hoveredLayerID {
                    bridge.engine?.dispatchCursorLeave(event, layerID: oldHover)
                }
                if let newHover = hitID {
                    bridge.engine?.dispatchCursorEnter(event, layerID: newHover)
                }
                hoveredLayerID = hitID
            }
            bridge.engine?.dispatchCursorMove(event)
            if leftDown != wasDown {
                if leftDown {
                    pressedLayerID = hitID
                    if let hitID {
                        bridge.engine?.dispatchCursorDown(event, layerID: hitID)
                    }
                    bridge.engine?.dispatchSceneCursorDown(event)
                } else {
                    if let pressedID = pressedLayerID {
                        bridge.engine?.dispatchCursorUp(event, layerID: pressedID)
                    }
                    bridge.engine?.dispatchSceneCursorUp(event)
                    if let pressedID = pressedLayerID, hitID == pressedID {
                        bridge.engine?.dispatchCursorClick(event, layerID: pressedID)
                    }
                    pressedLayerID = nil
                }
            }
            }
            pointerDirty = false
        }
        bridge.tick(deltaTime)
        if topologyRevision != (bridge.layerOrderRevision &+ bridge.layers.reduce(0, { $0 &+ $1.bag.topologyRevision })) { try organizeLayers() }
        if bridge.engine != nil { updateCamera(0) }
        frame.view = camera.view; frame.projection = camera.projection
        let state = bridge.sceneState(), c = state.clearColor
        let useHDR = state.bloom || bridge.general.get("hdr", false)
        let graph = SceneRenderGraph(
            commands: commandBuffer, gpu: gpu, assets: assets, pool: pool, width: w, height: h,
            colorFormat: useHDR ? .rgba16Float : .rgba8Unorm, globals: frame, bufferPool: bufferPool,
            persistentTargets: persistentEffectTargets,
            onWarning: { [bridge] key, message in bridge.recordWarning(key: key, message: message) })
        var dest = try graph.take()
        try graph.clear(dest, MTLClearColorMake(c.x, c.y, c.z, state.clearEnabled ? 1 : 0))
        evaluatedPoses.removeAll(keepingCapacity: true)
        transformsScratch.removeAll(keepingCapacity: true)
        func world(_ l: SceneLayer) -> simd_float4x4 {
            if let m = transformsScratch[l.id] { return m }
            let p = l.parent.withLock { $0 }, local = camera.localTransform(l)
            let m: simd_float4x4
            if let p {
                let props = l.currentProps()
                if props.hasAttachment, let attachmentName = props.attachmentName,
                   let attachmentTransform = puppetAttachmentTransform(parent: p, name: attachmentName) {
                    m = world(p) * attachmentTransform * local
                } else {
                    m = world(p) * local
                }
            } else {
                m = local
            }
            transformsScratch[l.id] = m
            return m
        }
        audibleScratch.removeAll(keepingCapacity: true)
        func drawLayers(_ layers: [SceneLayer], _ dest: inout any MTLTexture) throws {
            for l in layers {
                let props = l.currentProps()
                guard props.visible else { continue }
                var ancestor = l.parent.withLock { $0 }
                while let p = ancestor, p.visible { ancestor = p.parent.withLock { $0 } }
                if ancestor != nil { continue }
                if l.kind == .sound {
                    if soundEnabled && props.isPlaying {
                        do {
                            try sound(l); audibleScratch.insert(l.id)
                        } catch {
                            bridge.recordWarning(
                                key: "sound:\(l.id):\(l.bag.assetRevision)",
                                message: "Sound '\(l.name)' skipped: \(error.localizedDescription)")
                        }
                    }
                    continue
                }
                if l.kind == .light || l.kind == .group { continue }
                if failedLayerRevisions[l.id] == l.bag.assetRevision { continue }
                if l.kind == .image {
                    // Zero-scale or zero-alpha image layers rasterize zero pixels.
                    if props.alpha <= 0.0001 || props.scale.x == 0 || props.scale.y == 0 {
                        if !l.effects.contains(where: { $0.visible && $0.alpha > 0 }) { continue }
                    }
                }
                do {
                    if l.kind != .composition, try tryDrawLayerDirectly(l, world: world(l), dest: dest, graph: graph) {
                        continue
                    }
                    var source = try graph.take(), blend = l.bag.get("blending", "normal")
                    var filtered = false
                    do {
                        if l.kind == .composition {
                            try graph.clear(source)
                            try drawLayers(children[l.id] ?? [], &source)
                        } else {
                            filtered = try drawLayer(l, world: world(l), source: &source, background: dest, blend: &blend, graph: graph)
                        }
                        if !filtered { source = try graph.effects(l, source: source, background: dest) }
                        blend = Self.resolveColorBlendMode(l.bag["colorBlendMode"] ?? l.bag["colorblendmode"], fallback: blend)
                        dest = try graph.composite(l, over: dest, source: source, blend: blend)
                    } catch {
                        graph.give(source)
                        throw error
                    }
                } catch {
                    failedLayerRevisions[l.id] = l.bag.assetRevision
                    bridge.recordWarning(
                        key: "layer:\(l.id):\(l.bag.assetRevision)",
                        message: "Layer '\(l.name)' skipped: \(error.localizedDescription)")
                }
            }
        }
        try drawLayers(roots, &dest)
        for id in soundPlaying where !audibleScratch.contains(id) { sounds[id]?.pause() }
        soundPlaying = audibleScratch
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

    private func isLayerTreeVisible(_ l: SceneLayer) -> Bool {
        guard l.visible else { return false }
        var ancestor = l.parent.withLock { $0 }
        while let p = ancestor, p.visible { ancestor = p.parent.withLock { $0 } }
        return ancestor == nil
    }

    private func computeWorldTransforms() -> [Int: simd_float4x4] {
        evaluatedPoses.removeAll(keepingCapacity: true)
        var transforms: [Int: simd_float4x4] = [:]
        func world(_ l: SceneLayer) -> simd_float4x4 {
            if let m = transforms[l.id] { return m }
            let p = l.parent.withLock { $0 }, local = camera.localTransform(l)
            let m: simd_float4x4
            if let p {
                if let attachmentName = l.bag["attachment"]?.text, !attachmentName.isEmpty,
                   let attachmentTransform = puppetAttachmentTransform(parent: p, name: attachmentName) {
                    m = world(p) * attachmentTransform * local
                } else {
                    m = world(p) * local
                }
            } else {
                m = local
            }
            transforms[l.id] = m
            return m
        }
        for l in bridge.layers { _ = world(l) }
        return transforms
    }

    private func layerBounds(_ l: SceneLayer) -> (offset: SIMD2<Float>, halfSize: SIMD2<Float>)? {
        let f = l.bag.fields
        let fallback: SIMD2<Float>
        if let cached = layerFallbackSizes[l.id] {
            fallback = cached
        } else {
            switch l.kind {
            case .text: fallback = [512, 128]
            case .fullscreen: fallback = camera.canvas
            default: fallback = .zero
            }
        }
        let size = f.get("size", fallback)
        let halfSize = abs(size) * 0.5
        guard halfSize.x.isFinite, halfSize.y.isFinite, halfSize.x > 0, halfSize.y > 0 else { return nil }
        var offset = SIMD2<Float>.zero
        let align = f.get("alignment", "center").lowercased()
        if align.contains("left") { offset.x = size.x / 2 }
        if align.contains("right") { offset.x = -size.x / 2 }
        if align.contains("top") { offset.y = -size.y / 2 }
        if align.contains("bottom") { offset.y = size.y / 2 }
        return (offset, halfSize)
    }

    /// Top-down hit-test over visible layers using inverse world transforms and layer local bounding boxes.
    func hitTestLayer(atNormalizedPointer pointer: SIMD2<Float>, interactiveOnly: Bool = true) -> SceneLayer? {
        let clamped = simd_clamp(pointer, .zero, .one)
        let transforms = computeWorldTransforms()
        let viewProjection = camera.projection * camera.view
        guard abs(viewProjection.determinant) > 1e-8 else { return nil }
        let viewProjectionInverse = viewProjection.inverse
        let ndcXY = clamped * 2 - 1
        let nearH = viewProjectionInverse * SIMD4(ndcXY.x, ndcXY.y, 0, 1)
        let farH = viewProjectionInverse * SIMD4(ndcXY.x, ndcXY.y, 1, 1)
        guard abs(nearH.w) > 1e-8, abs(farH.w) > 1e-8 else { return nil }
        let rayStart = SIMD3(nearH.x, nearH.y, nearH.z) / nearH.w
        let rayEnd = SIMD3(farH.x, farH.y, farH.z) / farH.w
        let worldPoint = camera.worldPointer(clamped)

        func containsPointer(_ l: SceneLayer) -> Bool {
            guard let bounds = layerBounds(l), let worldMatrix = transforms[l.id],
                  abs(worldMatrix.determinant) > 1e-8
            else { return false }
            let worldInv = worldMatrix.inverse
            let localStart4 = worldInv * SIMD4(rayStart, 1)
            let localEnd4 = worldInv * SIMD4(rayEnd, 1)
            let localPoint: SIMD3<Float>
            if abs(localStart4.w) > 1e-8, abs(localEnd4.w) > 1e-8 {
                let lStart = SIMD3(localStart4.x, localStart4.y, localStart4.z) / localStart4.w
                let lEnd = SIMD3(localEnd4.x, localEnd4.y, localEnd4.z) / localEnd4.w
                let ld = lEnd - lStart
                if abs(ld.z) >= 1e-8 {
                    localPoint = lStart - ld * (lStart.z / ld.z)
                } else {
                    let wp = worldInv * SIMD4(worldPoint, 1)
                    guard abs(wp.w) > 1e-8 else { return false }
                    localPoint = SIMD3(wp.x, wp.y, wp.z) / wp.w
                }
            } else {
                let wp = worldInv * SIMD4(worldPoint, 1)
                guard abs(wp.w) > 1e-8 else { return false }
                localPoint = SIMD3(wp.x, wp.y, wp.z) / wp.w
            }
            let rel = SIMD2(localPoint.x, localPoint.y) - bounds.offset
            return abs(rel.x) <= bounds.halfSize.x && abs(rel.y) <= bounds.halfSize.y
        }

        func search(_ layers: [SceneLayer]) -> SceneLayer? {
            for l in layers.reversed() {
                guard isLayerTreeVisible(l) else { continue }
                if l.kind == .sound || l.kind == .light || l.kind == .group { continue }
                if l.kind == .composition {
                    if let childHit = search(children[l.id] ?? []) { return childHit }
                }
                if interactiveOnly && bridge.engine?.hasCursorHandlers(forLayerID: l.id) != true {
                    continue
                }
                if containsPointer(l) { return l }
            }
            return nil
        }
        return search(roots)
    }

    nonisolated static func resolveColorBlendMode(_ raw: ShaderValue?, fallback: String) -> String {
        guard let raw else { return fallback }
        if let text = raw.text, !text.isEmpty {
            if let code = Int(text) {
                return blendName(forWPECode: code) ?? fallback
            }
            return text
        }
        if let code = Int.decodeSceneValue(raw) {
            return blendName(forWPECode: code) ?? fallback
        }
        return fallback
    }

    nonisolated private static func blendName(forWPECode code: Int) -> String? {
        switch code {
        case 0: return nil
        case 1, 5: return "darken"
        case 2, 3, 4: return "multiply"
        case 6, 10: return "lighten"
        case 7, 8: return "screen"
        case 9, 31: return "additive"
        case 11, 12, 13, 14, 15, 16, 17: return "overlay"
        case 18, 19, 20: return "subtract"
        default: return nil
        }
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
