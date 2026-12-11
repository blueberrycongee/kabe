import Foundation
import KabeAssets
import KabeCore
import KabeScript
import KabeShader
@preconcurrency import Metal
import simd

extension SceneRenderer {
    private func sample(_ name: String, layer l: SceneLayer) throws -> SceneTexture {
        let sequence = try assets.sequence(name)
        if let video = sequence.video {
            l.attachVideo(video)
        }
        guard let sprite = sequence.sprite else { return sequence.sample(elapsed) }
        let proxy = l.textureAnimation
        var clock = textureClocks[l.id] ?? (name: name, time: 0.0, index: 0)
        if clock.name != name || proxy.frame != Double(clock.index) {
            clock.name = name; clock.time = sequence.time(atFrame: proxy.frame)
        }
        if proxy.isPlaying { clock.time += Double(frame.dt) * proxy.rate }
        clock.index = sequence.frame(atTime: clock.time)
        proxy.frame = Double(clock.index); proxy.bag["framecount"] = .number(Double(sprite.frames.count))
        textureClocks[l.id] = clock
        return sequence.sample(clock.time)
    }

    func drawLayer(
        _ l: SceneLayer, world: simd_float4x4, source: inout any MTLTexture,
        background: any MTLTexture, blend: inout String, graph: SceneRenderGraph
    ) throws -> Bool {
        let f = l.bag.fields
        var image: SceneTexture?
        var descriptor: SceneFields = [:], material = f["material"]?.text
        switch l.kind {
        case .image, .model, .fullscreen:
            let definition = try assets.imageSource(l)
            material = definition.material; descriptor = definition.descriptor
            if let model = definition.model {
                return try drawModel(
                    model, layer: l, material: material, world: world, cropOffset: descriptor.get("cropoffset", SIMD2<Float>.zero),
                    source: &source, background: background, blend: &blend, graph: graph)
            }
            if let tex = definition.texture { image = try sample(tex, layer: l) }
        case .text: image = try SceneTexture(texts[l.id, default: SceneTextRenderer()].texture(for: l, device: device, vfs: assets.vfs))
        case .particle:
            try drawParticles(l, material: material, world: world, source: &source, blend: &blend, graph: graph)
            return false
        default: break
        }
        let passes = try assets.layerPasses(
            material: material, defaultShader: l.kind == .fullscreen ? "passthrough" : "genericimage2", layer: l)
        var pass = passes[0]
        if image == nil, let tex = pass.textures.first?.text { image = try sample(tex, layer: l) }
        let isComposeLayer = image == nil && l.kind != .fullscreen && (
            (f["image"]?.text?.lowercased().contains("composelayer") ?? false)
            || f.get("copybackground", false)
        )
        if image == nil {
            if l.kind == .fullscreen || isComposeLayer {
                image = SceneTexture(background)
            } else {
                image = try assets.texture("util/white")
            }
        }
        guard let image else { throw KabeError.invalidFormat("Missing layer texture") }
        // The first input may be a sampled atlas frame or a video frame. Do not re-resolve its path in draw().
        if !pass.textures.isEmpty { pass.textures[0] = .null }
        let fallback = SIMD2<Float>(descriptor.get("width", image.logicalSize.x), descriptor.get("height", image.logicalSize.y))
        layerFallbackSizes[l.id] = fallback
        let size = f.get("size", fallback)
        var offset = SIMD2<Float>.zero
        let align = f.get("alignment", "center").lowercased()
        if align.contains("left") { offset.x = size.x / 2 }
        if align.contains("right") { offset.x = -size.x / 2 }
        if align.contains("top") { offset.y = -size.y / 2 }
        if align.contains("bottom") { offset.y = size.y / 2 }
        offset += descriptor.get("cropoffset", SIMD2<Float>.zero)
        let m = world * translation(SIMD3(offset, 0)) * scaling(SIMD3(size / 2, 1))
        let projectedUV = try gpu.pipeline(pass, format: graph.colorFormat, alpha: false, depth: false).reflection.globalUniforms
        let bakeUV =
            image.uv != matrix_identity_float3x3
            && projectedUV.isDisjoint(with: ["g_Texture0Rotation", "g_Texture0Translation"])
        let uvVertices: [KabeShaderVertex]?
        if isComposeLayer {
            // Sample the exact screen-space sub-rectangle of `background` covered by this compose quad.
            let vp = camera.projection * camera.view * m
            let corners: [SIMD3<Float>] = [[-1, -1, 0], [1, -1, 0], [1, 1, 0], [-1, 1, 0]]
            uvVertices = [0, 1, 2, 0, 2, 3].map { idx in
                let p = corners[idx]
                let clip = vp * SIMD4<Float>(p.x, p.y, 0, 1)
                let w = abs(clip.w) > 1e-6 ? clip.w : 1
                let ndc = SIMD2<Float>(clip.x / w, clip.y / w)
                return KabeShaderVertex(position: p, texCoord: [(ndc.x + 1) * 0.5, (1 - ndc.y) * 0.5])
            }
        } else {
            uvVertices = bakeUV ? sceneQuad(uv: image.uv) : nil
        }
        // Image effects address layer UVs, not the viewport. Moving the camera must
        // not move a mask or change the wavelength of an authored effect.
        let local = l.kind != .fullscreen && (!passes.isEmpty || l.effects.contains { $0.visible })
        var surface = source
        if local {
            var dim = simd_clamp(abs(size) * resolutionScale, SIMD2(repeating: 1), SIMD2(repeating: 16384))
            // Cap offscreen local effect FBOs proportionally to the active render viewport to avoid
            // allocating 70MB+ 4K/5K scratch buffers for oversized layers on 1080p/2.5K screens.
            let maxEdge = min(Float(max(graph.width, graph.height)), 1600)
            let longest = max(dim.x, dim.y)
            if longest > maxEdge, maxEdge > 0 {
                dim *= (maxEdge / longest)
            }
            surface = try graph.take(width: max(1, Int(ceil(dim.x))), height: max(1, Int(ceil(dim.y))))
        }
        try graph.draw(
            pass, to: surface, inputs: [0: image], vertexValues: uvVertices, transform: local || l.kind == .fullscreen ? nil : m)
        blend = pass.blend
        for p in passes.dropFirst() {
            let next = try graph.take(width: surface.width, height: surface.height)
            try graph.draw(p, to: next, inputs: [0: SceneTexture(surface)])
            graph.give(surface); surface = next
        }
        if local {
            surface = try graph.effects(l, source: surface, background: background, layerTransform: m)
            try graph.draw(.init(shader: "genericimage2"), to: source, inputs: [0: SceneTexture(surface)], transform: m)
            graph.give(surface)
        } else {
            source = surface
        }
        return local
    }

    /// Fast path: renders a simple effect-free image/text/particle layer directly onto `dest`
    /// with hardware blending, avoiding offscreen FBO allocation, clear, and `#blend` composite pass.
    /// Returns `true` if drawn directly onto `dest`, or `false` if the caller should use the full offscreen path.
    func tryDrawLayerDirectly(
        _ l: SceneLayer, world: simd_float4x4, dest: any MTLTexture, graph: SceneRenderGraph
    ) throws -> Bool {
        guard l.kind == .image || l.kind == .text || l.kind == .particle else { return false }
        if !l.effects.isEmpty, l.effects.contains(where: { $0.visible && $0.alpha > 0 }) { return false }
        let props = l.currentProps()
        guard props.alpha >= 0.9999 else { return false }
        if l.kind != .text, props.color != .one { return false }

        let explicitBlend = props.explicitBlend

        if l.kind == .particle {
            return try drawParticlesDirectly(l, world: world, dest: dest, explicitBlend: explicitBlend, graph: graph)
        }

        if l.kind == .image {
            if let img = l.bag["image"]?.text?.lowercased(), img.contains("composelayer") { return false }
            let assetRev = l.bag.assetRevision
            let destFmt = dest.pixelFormat.rawValue
            if let cached = directImageCache[l.id], cached.assetRevision == assetRev, cached.format == destFmt {
                let image: SceneTexture
                let uvVerts: [KabeShaderVertex]?
                if cached.isAnimated, let texName = cached.textureName {
                    image = try sample(texName, layer: l)
                    uvVerts = (cached.bakeUV && image.uv != matrix_identity_float3x3) ? sceneQuad(uv: image.uv) : nil
                } else {
                    image = cached.staticImage
                    uvVerts = cached.uvVertices
                }
                let size = props.hasExplicitSize ? SIMD2<Float>(props.size) : cached.fallbackSize
                let offset = props.alignmentFactor * size + cached.cropOffset
                let m = world * translation(SIMD3(offset, 0)) * scaling(SIMD3(size * 0.5, 1))
                var slots = SceneTextureSlots()
                slots.t0 = image
                try graph.drawSlots(
                    cached.pass, to: dest, inputs: slots, vertexValues: uvVerts, transform: m,
                    load: true, blendPreset: cached.blendPreset, preResolvedPipeline: cached.pipeline)
                return true
            }
        }

        var image: SceneTexture?
        var resolvedTexName: String?
        var descriptor: SceneFields = [:]
        var material = l.bag["material"]?.text
        if l.kind == .image {
            let definition = try assets.imageSource(l)
            if definition.model != nil { return false }
            material = definition.material; descriptor = definition.descriptor
            if let tex = definition.texture {
                resolvedTexName = tex
                image = try sample(tex, layer: l)
            }
        } else if l.kind == .text {
            image = try SceneTexture(texts[l.id, default: SceneTextRenderer()].texture(for: l, device: device, vfs: assets.vfs))
        }
        let passes = try assets.layerPasses(material: material, defaultShader: "genericimage2", layer: l)
        guard passes.count == 1 else { return false }
        var pass = passes[0]
        let effectiveBlend = explicitBlend.isEmpty ? pass.blend.lowercased() : explicitBlend
        let blendPreset: SceneGPU.BlendPreset
        switch effectiveBlend {
        case "", "normal", "translucent": blendPreset = .alpha
        case "additive": blendPreset = .additive
        default: return false
        }
        if image == nil, let tex = pass.textures.first?.text {
            resolvedTexName = tex
            image = try sample(tex, layer: l)
        }
        if image == nil { image = try assets.texture("util/white") }
        guard let image else { return false }
        if !pass.textures.isEmpty { pass.textures[0] = .null }
        let fallback = SIMD2<Float>(descriptor.get("width", image.logicalSize.x), descriptor.get("height", image.logicalSize.y))
        layerFallbackSizes[l.id] = fallback
        let size = props.hasExplicitSize ? SIMD2<Float>(props.size) : fallback
        let cropOffset = descriptor.get("cropoffset", SIMD2<Float>.zero)
        let offset = props.alignmentFactor * size + cropOffset
        let m = world * translation(SIMD3(offset, 0)) * scaling(SIMD3(size * 0.5, 1))
        let pipeline = try gpu.pipeline(pass, format: dest.pixelFormat, alpha: false, depth: false, blendPreset: blendPreset)
        let projectedUV = pipeline.reflection.globalUniforms
        let needsBakedUV = projectedUV.isDisjoint(with: ["g_Texture0Rotation", "g_Texture0Translation"])
        let bakeUV = image.uv != matrix_identity_float3x3 && needsBakedUV
        let uvVertices = bakeUV ? sceneQuad(uv: image.uv) : nil
        if l.kind == .image {
            let isAnimated: Bool
            if let resolvedTexName, let seq = try? assets.sequence(resolvedTexName) {
                isAnimated = seq.sprite != nil || seq.video != nil
            } else {
                isAnimated = false
            }
            directImageCache[l.id] = DirectImageCacheEntry(
                assetRevision: l.bag.assetRevision,
                format: dest.pixelFormat.rawValue,
                pass: pass,
                pipeline: pipeline,
                blendPreset: blendPreset,
                textureName: resolvedTexName,
                staticImage: image,
                isAnimated: isAnimated,
                bakeUV: needsBakedUV,
                fallbackSize: fallback,
                cropOffset: cropOffset,
                uvVertices: uvVertices)
        }
        var slots = SceneTextureSlots()
        slots.t0 = image
        try graph.drawSlots(
            pass, to: dest, inputs: slots, vertexValues: uvVertices, transform: m,
            load: true, blendPreset: blendPreset, preResolvedPipeline: pipeline)
        return true
    }

    private func drawParticlesDirectly(
        _ l: SceneLayer, world: simd_float4x4, dest: any MTLTexture, explicitBlend: String, graph: SceneRenderGraph
    ) throws -> Bool {
        guard let raw = l.bag["particle"] else { return false }
        let bag: SceneBag
        if let path = raw.text {
            bag = try assets.json(path, layer: l)
        } else {
            bag = particles[l.id]?.definition ?? SceneBag(raw.fields)
            for (key, value) in raw.fields { bag[key] = value }
        }
        let material = l.bag["material"]?.text
        var pass = try assets.passes(material: material ?? bag["material"]?.text, defaultShader: "genericparticle", layer: l)[0]
        pass.override(l.bag.fields)
        let effectiveBlend = explicitBlend.isEmpty ? pass.blend.lowercased() : explicitBlend
        let blendPreset: SceneGPU.BlendPreset
        switch effectiveBlend {
        case "", "normal", "translucent": blendPreset = .alpha
        case "additive": blendPreset = .additive
        default: return false
        }

        if particles[l.id] == nil || (raw.text != nil && particles[l.id]?.definition !== bag) {
            particles[l.id] = .init(definition: bag, seed: UInt64(truncatingIfNeeded: l.id))
        }
        particles[l.id]!.setInstanceOverride(l.bag["instanceoverride"]?.fields, revision: l.bag.revision)
        let inv = world.inverse
        let cursor4 = inv * SIMD4(camera.worldPointer(frame.pointer), 1)
        let cursor = SIMD3(cursor4.x, cursor4.y, cursor4.z)
        let basis = (camera.view * world).inverse
        func unit(_ v: SIMD4<Float>) -> SIMD3<Float> {
            let a = SIMD3(v.x, v.y, v.z)
            return a / max(0.00001, simd_length(a))
        }
        let rightAxis = unit(basis.columns.0), upAxis = unit(basis.columns.1)
        if l.isPlaying { particles[l.id]!.advance(frame.dt, cursor: cursor, emitter: world, audio: frame.audio) }
        let sequence = try assets.sequence(pass.textures.first?.text ?? "util/white")
        if !pass.textures.isEmpty { pass.textures[0] = .null }
        let batches = particles[l.id]!.batches(
            right: rightAxis, up: upAxis, sequence: sequence, world: world, canvasCenter: camera.canvas * 0.5)
        if !batches.isEmpty {
            let pipeline = try gpu.pipeline(pass, format: dest.pixelFormat, alpha: false, depth: false, blendPreset: blendPreset)
            for batch in batches {
                var slots = SceneTextureSlots()
                slots.t0 = sequence.sprite == nil ? sequence.sample(elapsed) : sequence.images[batch.image]
                try graph.drawSlots(
                    pass, to: dest, inputs: slots, vertexValues: batch.vertices, count: batch.vertices.count,
                    transform: world, load: true, blendPreset: blendPreset, preResolvedPipeline: pipeline)
            }
        }
        // Render any child sub-particle systems (e.g. emberglow.json on ember.json).
        try drawChildParticles(bag: bag, layer: l, world: world, cursor: cursor, rightAxis: rightAxis, upAxis: upAxis, target: dest, load: true, direct: true, graph: graph)
        return true
    }

    private func drawChildParticles(
        bag: SceneBag, layer l: SceneLayer, world: simd_float4x4, cursor: SIMD3<Float>,
        rightAxis: SIMD3<Float>, upAxis: SIMD3<Float>, target: any MTLTexture,
        load: Bool, direct: Bool, graph: SceneRenderGraph,
        parentSystem: SceneParticleSystem? = nil, keyPrefix: String? = nil, depth: Int = 0
    ) throws {
        let children = bag.fields.entries("children")
        guard !children.isEmpty, depth < 6 else { return }
        var hasDrawn = load
        let parent = parentSystem ?? particles[l.id]
        let keyRoot = keyPrefix ?? "\(l.id)"
        for (idx, child) in children.enumerated() {
            guard let childPath = child["name"]?.text, !childPath.isEmpty else { continue }
            guard let childBag = try? assets.json(childPath, layer: l) else { continue }
            guard var childPass = try? assets.passes(material: childBag["material"]?.text, defaultShader: "genericparticle", layer: l).first else { continue }
            guard let childSeq = try? assets.sequence(childPass.textures.first?.text ?? "util/white") else { continue }
            if !childPass.textures.isEmpty { childPass.textures[0] = .null }
            let childBlend: SceneGPU.BlendPreset = childPass.blend.lowercased() == "additive" ? .additive : .alpha
            let type = child.get("type", "static")
            let childOrigin = child.get("origin", child.get("offset", SIMD3<Float>.zero))
            let childScale = child.get("scale", SIMD3<Float>.one)
            let childAngles = child.get("angles", SIMD3<Float>.zero)
            let rotation = simd_quatf(angle: childAngles.z, axis: [0, 0, 1])
                * simd_quatf(angle: childAngles.y, axis: [0, 1, 0])
                * simd_quatf(angle: childAngles.x, axis: [1, 0, 0])
            let baseLocal = translation(childOrigin) * simd_float4x4(rotation) * scaling(childScale)
            let probability = child.get("prob", child.get("probability", Float(1)))
            let maximumInstances = max(1, child.get("maxcount", 20))

            var instances: [(key: String, local: simd_float4x4)] = []
            if type == "static" {
                instances.append((keyRoot + ":\(idx):\(childPath)", baseLocal))
            } else if let parent {
                let wanted: ParticleEventKind? = type == "eventspawn" ? .spawn : type == "eventdeath" ? .death : nil
                if type == "eventfollow" {
                    // Follow children remain anchored to their parent particle while it is alive.
                    let prefix = keyRoot + ":\(idx):\(childPath):follow:"
                    var liveIDs = Set<Int>()
                    for parentParticle in parent.liveParticles {
                        liveIDs.insert(parentParticle.id)
                        let key = prefix + "\(parentParticle.id)"
                        childParticles[key]?.eventAnchor = parentParticle.p
                        instances.append((key, baseLocal * translation(parentParticle.p)))
                    }
                    for key in Array(childParticles.keys) where key.hasPrefix(prefix) {
                        let suffix = key.dropFirst(prefix.count)
                        if let id = Int(suffix), !liveIDs.contains(id) { childParticles.removeValue(forKey: key) }
                    }
                } else if let wanted {
                    let prefix = keyRoot + ":\(idx):\(childPath):\(type):"
                    // Existing event instances are persistent independent subsystems; spawn/death
                    // events only create additional instances in later frames.
                    for key in Array(childParticles.keys) where key.hasPrefix(prefix) {
                        if let anchor = childParticles[key]?.eventAnchor {
                            instances.append((key, baseLocal * translation(anchor)))
                        }
                    }
                    for event in parent.events where event.kind == wanted {
                        let key = prefix + "\(event.id)"
                        guard !instances.contains(where: { $0.key == key }) else { continue }
                        guard instances.count < maximumInstances else { break }
                        let ticket = Float((UInt(bitPattern: event.id) &* 2654435761) % 1000) / 1000
                        guard ticket <= probability else { continue }
                        var spawned = SceneParticleSystem(definition: childBag, seed: UInt64(truncatingIfNeeded: event.id &+ l.id))
                        spawned.eventAnchor = event.position
                        childParticles[key] = spawned
                        instances.append((key, baseLocal * translation(event.position)))
                    }
                    if type == "eventspawn" {
                        let liveIDs = Set(parent.liveParticles.map(\.id))
                        for key in Array(childParticles.keys) where key.hasPrefix(prefix) {
                            let suffix = key.dropFirst(prefix.count)
                            if let id = Int(suffix) { childParticles[key]?.emissionEnabled = liveIDs.contains(id) }
                        }
                    }
                    for key in Array(childParticles.keys) where key.hasPrefix(prefix) {
                        if childParticles[key]?.count == 0, childParticles[key]?.hasEmitted == true,
                           childParticles[key]?.emissionEnabled == false {
                            childParticles.removeValue(forKey: key)
                        }
                    }
                }
            }

            for instance in instances {
                let key = instance.key
                if childParticles[key] == nil || childParticles[key]?.definition !== childBag {
                    let seedSuffix = abs(instance.key.hashValue)
                    childParticles[key] = .init(definition: childBag, seed: UInt64(truncatingIfNeeded: l.id &* 31 &+ idx &+ seedSuffix))
                }
                childParticles[key]!.setInstanceOverride(l.bag["instanceoverride"]?.fields, revision: l.bag.revision)
                let childWorld = world * instance.local
                let cursorLocal4 = instance.local.inverse * SIMD4(cursor, 1)
                let childCursor = SIMD3(cursorLocal4.x, cursorLocal4.y, cursorLocal4.z)
                if l.isPlaying { childParticles[key]!.advance(frame.dt, cursor: childCursor, emitter: childWorld, audio: frame.audio) }
                if type == "eventdeath" { childParticles[key]!.emissionEnabled = false }
                let childBatches = childParticles[key]!.batches(
                    right: rightAxis, up: upAxis, sequence: childSeq, world: childWorld, canvasCenter: camera.canvas * 0.5)
                for batch in childBatches {
                    let image = childSeq.sprite == nil ? childSeq.sample(elapsed) : childSeq.images[batch.image]
                    try graph.draw(
                        childPass, to: target, inputs: [0: image], vertexValues: batch.vertices, count: batch.vertices.count,
                        transform: childWorld, load: hasDrawn, alpha: !direct, blendPreset: direct ? childBlend : nil)
                    hasDrawn = true
                }
                try drawChildParticles(
                    bag: childBag, layer: l, world: childWorld, cursor: childCursor,
                    rightAxis: rightAxis, upAxis: upAxis, target: target,
                    load: hasDrawn, direct: direct, graph: graph,
                    parentSystem: childParticles[key], keyPrefix: key, depth: depth + 1)
            }
        }
    }

    private func drawParticles(
        _ l: SceneLayer, material: String?, world: simd_float4x4, source: inout any MTLTexture,
        blend: inout String, graph: SceneRenderGraph
    ) throws {
        guard let raw = l.bag["particle"] else { throw KabeError.invalidFormat("Missing particle definition") }
        let bag: SceneBag
        if let path = raw.text {
            bag = try assets.json(path, layer: l)
        } else {
            bag = particles[l.id]?.definition ?? SceneBag(raw.fields)
            for (key, value) in raw.fields { bag[key] = value }
        }
        if particles[l.id] == nil || (raw.text != nil && particles[l.id]?.definition !== bag) {
            particles[l.id] = .init(definition: bag, seed: UInt64(truncatingIfNeeded: l.id))
        }
        particles[l.id]!.setInstanceOverride(l.bag["instanceoverride"]?.fields, revision: l.bag.revision)
        let inv = world.inverse
        let cursor4 = inv * SIMD4(camera.worldPointer(frame.pointer), 1)
        let cursor = SIMD3(cursor4.x, cursor4.y, cursor4.z)
        let basis = (camera.view * world).inverse
        func unit(_ v: SIMD4<Float>) -> SIMD3<Float> {
            let a = SIMD3(v.x, v.y, v.z)
            return a / max(0.00001, simd_length(a))
        }
        let rightAxis = unit(basis.columns.0), upAxis = unit(basis.columns.1)
        if l.isPlaying { particles[l.id]!.advance(frame.dt, cursor: cursor, emitter: world, audio: frame.audio) }
        var pass = try assets.passes(material: material ?? bag["material"]?.text, defaultShader: "genericparticle", layer: l)[0]
        pass.override(l.bag.fields)
        let sequence = try assets.sequence(pass.textures.first?.text ?? "util/white")
        if !pass.textures.isEmpty { pass.textures[0] = .null }
        let batches = particles[l.id]!.batches(
            right: rightAxis, up: upAxis, sequence: sequence, world: world, canvasCenter: camera.canvas * 0.5)
        if batches.isEmpty {
            try graph.clear(source)
        } else {
            for (i, batch) in batches.enumerated() {
                let image = sequence.sprite == nil ? sequence.sample(elapsed) : sequence.images[batch.image]
                try graph.draw(
                    pass, to: source, inputs: [0: image], vertexValues: batch.vertices, count: batch.vertices.count,
                    transform: world, load: i != 0, alpha: true)
            }
        }
        try drawChildParticles(bag: bag, layer: l, world: world, cursor: cursor, rightAxis: rightAxis, upAxis: upAxis, target: source, load: !batches.isEmpty, direct: false, graph: graph)
        blend = pass.blend
        let next = try graph.take()
        try graph.draw(.init(shader: "#straight"), to: next, inputs: [0: SceneTexture(source)])
        graph.give(source); source = next
    }

    func evaluatePuppetPose(
        for l: SceneLayer, model: SceneModel, cropOffset: SIMD2<Float>
    ) -> EvaluatedPuppetPose? {
        if let cached = evaluatedPoses[l.id] { return cached }
        guard let skeleton = model.skeleton else { return nil }
        let boneWorlds: [simd_float4x4]
        if l.animations.isEmpty {
            boneWorlds = MdlPoseEvaluator.boneWorlds(skeleton: skeleton, animation: model.animations.first, at: elapsed)
        } else {
            var poseLayers: [MdlPoseLayer] = []
            for a in l.animations where a.bag.get("visible", true) {
                let id = a.bag.get("animation", a.bag.get("id", -1))
                guard
                    let clip = model.animations.first(where: { $0.id == id || $0.name == a.name }) ?? model.animations.first
                else { continue }
                a.bag["framecount"] = .number(Double(clip.frameCount))
                if a.isPlaying && l.isPlaying { a.frame += Double(frame.dt * clip.fps) * a.rate }
                var weight = a.blend
                let seconds = a.frame / Double(clip.fps)
                let fade = a.bag.get("blendtime", 0.5)
                if a.bag.get("blendin", false), fade > 0 { weight *= min(1, max(0, seconds / fade)) }
                if a.bag.get("blendout", false), fade > 0, clip.mode != .loop {
                    weight *= min(1, max(0, (Double(clip.frameCount) / Double(clip.fps) - seconds) / fade))
                }
                poseLayers.append(
                    MdlPoseLayer(
                        animation: clip, time: seconds, blend: weight,
                        visible: true, additive: a.bag.get("additive", false)))
            }
            boneWorlds = MdlPoseEvaluator.boneWorlds(skeleton: skeleton, layers: poseLayers)
        }
        var palette = zip(boneWorlds, skeleton.inverseBindMatrices).map(*)
        palette += Array(repeating: matrix_identity_float4x4, count: max(0, 128 - palette.count))
        let pose = EvaluatedPuppetPose(
            cropOffset: cropOffset, boneWorlds: boneWorlds, palette: palette, attachments: model.attachments)
        evaluatedPoses[l.id] = pose
        return pose
    }

    func puppetAttachmentTransform(parent p: SceneLayer, name: String) -> simd_float4x4? {
        guard [.image, .model].contains(p.kind),
              let definition = try? assets.imageSource(p),
              let model = definition.model,
              let attachment = model.attachments[name] ?? model.attachments[name.lowercased()]
        else { return nil }
        let cropOffset = definition.descriptor.get("cropoffset", SIMD2<Float>.zero)
        let boneMatrix: simd_float4x4
        if let boneIndex = attachment.boneIndex,
           let pose = evaluatePuppetPose(for: p, model: model, cropOffset: cropOffset),
           pose.boneWorlds.indices.contains(boneIndex) {
            boneMatrix = pose.boneWorlds[boneIndex]
        } else {
            boneMatrix = matrix_identity_float4x4
        }
        return translation(SIMD3(cropOffset, 0)) * boneMatrix * attachment.transform
    }

    private func drawModel(
        _ model: SceneModel, layer l: SceneLayer, material: String?, world: simd_float4x4,
        cropOffset: SIMD2<Float>, source: inout any MTLTexture, background: any MTLTexture,
        blend: inout String, graph: SceneRenderGraph
    ) throws -> Bool {
        var palette: (any MTLBuffer)?
        if let pose = evaluatePuppetPose(for: l, model: model, cropOffset: cropOffset) {
            palette = try buffer(pose.palette, device)
        }
        let applyEffectsPreSkinning = l.kind == .image && l.effects.contains { $0.visible && $0.alpha > 0 }
        var prefilteredTextures: [String: any MTLTexture] = [:]
        defer { for tex in prefilteredTextures.values { graph.give(tex) } }
        var effectsApplied = false
        var depth: (any MTLTexture)?
        defer { if let depth { graph.give(depth) } }
        var load = false
        var usedAlphaBlend = false
        for mesh in model.meshes {
            for var pass in try assets.meshPasses(mesh, material: material, layer: l) {
                var inputs: [Int: SceneTexture] = [:]
                if applyEffectsPreSkinning, let texName = pass.textures.first?.text, !texName.isEmpty, !texName.hasPrefix("_rt_") {
                    let filteredTex: any MTLTexture
                    if let cached = prefilteredTextures[texName] {
                        filteredTex = cached
                    } else {
                        let base = try sample(texName, layer: l)
                        var dim = SIMD2<Float>(Float(base.texture.width), Float(base.texture.height))
                        let maxEdge = min(Float(max(graph.width, graph.height)), 2048)
                        let longest = max(dim.x, dim.y)
                        if longest > maxEdge, maxEdge > 0 { dim *= (maxEdge / longest) }
                        var surface = try graph.take(width: max(1, Int(ceil(dim.x))), height: max(1, Int(ceil(dim.y))))
                        try graph.draw(.init(shader: "passthrough"), to: surface, inputs: [0: base])
                        surface = try graph.effects(l, source: surface, background: background)
                        prefilteredTextures[texName] = surface
                        filteredTex = surface
                    }
                    var wrapped = SceneTexture(filteredTex)
                    wrapped.sampler = (try? assets.texture(texName, at: elapsed))?.sampler
                    inputs[0] = wrapped
                    pass.textures[0] = .null
                    effectsApplied = true
                }
                if pass.shader == "#lit" || pass.shader == "generic3d" {
                    let state = bridge.sceneState()
                    pass.constants["ambient"] = ShaderValue(.init(state.ambientColor))
                    pass.constants["sky"] = ShaderValue(.init(state.skylightColor))
                    if let light = bridge.layers.first(where: { $0.kind == .light && $0.visible }) {
                        pass.constants["lightColor"] = ShaderValue(.init(light.color * light.bag.get("intensity", 1.0)))
                        pass.constants["lightDirection"] = ShaderValue(.init(light.origin - l.origin))
                    }
                }
                let lowerBlend = pass.blend.lowercased()
                let useAlpha = !pass.depthTest || lowerBlend == "translucent" || lowerBlend == "additive"
                let blendPreset: SceneGPU.BlendPreset? =
                    lowerBlend == "additive" ? .additive : (useAlpha ? .alpha : nil)
                let passDepth: (any MTLTexture)?
                if pass.depthTest {
                    if depth == nil { depth = try graph.take(depth: true) }
                    passDepth = depth
                } else {
                    passDepth = nil
                }
                try graph.draw(
                    pass, to: source, inputs: inputs, vertices: mesh.vertices, indices: mesh.indices, count: mesh.count,
                    transform: world * translation(SIMD3(cropOffset, 0)), palette: palette, load: load,
                    alpha: useAlpha, blendPreset: blendPreset, depth: passDepth)
                if useAlpha { usedAlphaBlend = true }
                blend = pass.blend; load = true
            }
        }
        if !load {
            try graph.clear(source)
        } else if usedAlphaBlend {
            let next = try graph.take()
            try graph.draw(.init(shader: "#straight"), to: next, inputs: [0: SceneTexture(source)])
            graph.give(source); source = next
        }
        return effectsApplied
    }
}
