import Foundation
import KabeAssets
import KabeCore
import KabeShader
import KabeVideo
@preconcurrency import Metal
@preconcurrency import MetalKit
import simd

private struct SceneMount: VFSMount {
    let source: any VirtualFileSystem
    var mountName: String { "scene" }
    func exists(_ path: String) -> Bool { source.exists(path) }
    func readData(_ path: String) throws -> Data { try source.readData(path) }
    func listFiles(prefix: String) -> [String] { source.listFiles(prefix: prefix) }
}

struct SceneTexture {
    let texture: any MTLTexture
    var sampler: (any MTLSamplerState)?
    var videoFrame: VideoFrame?
    var logicalSize: SIMD2<Float>
    var resolutionLogicalSize: SIMD2<Float>?
    var uv = matrix_identity_float3x3
    var spriteUV = matrix_identity_float3x3
    init(_ texture: any MTLTexture) {
        self.texture = texture
        logicalSize = [Float(texture.width), Float(texture.height)]
    }
    var resolution: SIMD4<Float> {
        let logical = resolutionLogicalSize ?? logicalSize
        return [Float(texture.width), Float(texture.height), logical.x, logical.y]
    }
}

struct AnimatedTexture {
    let images: [SceneTexture]
    let sprite: TexSpriteAnimation?
    let video: VideoWallpaperController?
    private let starts: [Double]
    init(images: [SceneTexture], sprite: TexSpriteAnimation?, video: VideoWallpaperController?) {
        self.images = images; self.sprite = sprite; self.video = video
        var t = 0.0
        starts =
            sprite?.frames.map { f in
                defer { t += Double(f.frameTime) }; return t
            } ?? []
    }
    func time(atFrame frame: Double) -> Double {
        guard !starts.isEmpty, frame.isFinite else { return 0 }
        let index = Int(min(Double(starts.count - 1), max(0, frame)))
        return starts[index]
    }
    func frame(atTime time: Double) -> Int {
        guard let duration = sprite?.duration, duration > 0, time.isFinite else { return 0 }
        var phase = time.truncatingRemainder(dividingBy: duration)
        if phase < 0 { phase += duration }
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= phase { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }
    func sample(_ time: Double) -> SceneTexture {
        if let frame = video?.latestFrame, let t = frame.metalTexture {
            var result = SceneTexture(t); result.videoFrame = frame
            return result
        }
        guard let f = sprite?.sampleFrame(at: time), images.indices.contains(f.imageId) else { return images[0] }
        var result = images[f.imageId]
        if let sprite, sprite.gifWidth > 0, sprite.gifHeight > 0 {
            result.logicalSize = [Float(sprite.gifWidth), Float(sprite.gifHeight)]
        }
        result.uv = f.uvTransform
        result.spriteUV = f.uvTransform
        return result
    }
}

struct SceneMesh {
    let vertices, indices: any MTLBuffer
    let count: Int
    let material: String?
    let skinned: Bool
}
struct SceneModel {
    let meshes: [SceneMesh]
    let skeleton: MdlSkeleton?
    let animations: [MdlAnimation]
    let attachments: [String: MdlAttachment]
}

struct SceneImageSource {
    var descriptor: SceneFields = [:]
    var model: SceneModel?
    var material, texture: String?
}

final class SceneResources {
    let vfs: CompositeVFS
    let device: any MTLDevice
    let builtinLighting: Bool
    let builtinImageVertex: Bool
    let builtinImage4Vertex: Bool
    private let bridge: SceneScriptBridge
    private struct MeshKey: Hashable { let path, skeleton: String; let clips: [String] }
    private var textures: [String: AnimatedTexture] = [:], models: [MeshKey: SceneModel] = [:]
    private struct JSONKey: Hashable { let layer: Int; let effect: ObjectIdentifier?; let path: String }
    private var documents: [JSONKey: SceneBag] = [:]
    private struct PassCacheKey: Hashable { let material: String; let defaultShader: String; let layer: Int; let effect: ObjectIdentifier? }
    private struct PassCacheEntry { let revision: UInt64; let passes: [ScenePass] }
    private var passCache: [PassCacheKey: PassCacheEntry] = [:]
    private struct LayerPassCacheKey: Hashable { let material: String; let defaultShader: String; let layer: Int }
    private struct LayerPassCacheEntry {
        let input: SceneFields
        let base: [ScenePass]
        let result: [ScenePass]
        let layerRevision: UInt64
        let materialBag: SceneBag?
        let materialRevision: UInt64
    }
    private var layerPassCache: [LayerPassCacheKey: LayerPassCacheEntry] = [:]
    private struct ImageSourceCacheEntry {
        let layerRevision: UInt64
        let descriptorBag: SceneBag?
        let descriptorRevision: UInt64
        let source: SceneImageSource
    }
    private var imageSourceCache: [Int: ImageSourceCacheEntry] = [:]
    private struct MeshPassCacheKey: Hashable { let layer: Int; let material: String; let skinned: Bool }
    private struct MeshPassCacheEntry {
        let layerRevision: UInt64
        let materialBag: SceneBag?
        let materialRevision: UInt64
        let passes: [ScenePass]
    }
    private var meshPassCache: [MeshPassCacheKey: MeshPassCacheEntry] = [:]
    private struct EffectPassCacheKey: Hashable { let layer: Int; let effect: ObjectIdentifier }
    private struct BagRevisionDependency { let bag: SceneBag; let revision: UInt64 }
    private struct EffectPassCacheEntry {
        let effectRevision: UInt64
        let definitionBag: SceneBag
        let definitionRevision: UInt64
        let materialDependencies: [BagRevisionDependency]
        let plan: EffectPassPlan
    }
    private var effectPassCache: [EffectPassCacheKey: EffectPassCacheEntry] = [:]
    private var vfsExistsCache: [String: Bool] = [:]
    private var resolvedPathCache: [String: String] = [:]

    init(device: any MTLDevice, vfs: any VirtualFileSystem, bridge: SceneScriptBridge) {
        self.device = device; self.bridge = bridge
        builtinLighting = !vfs.exists("shaders/generic3d.frag")
        builtinImageVertex = !vfs.exists("shaders/genericimage2.vert")
        builtinImage4Vertex = !vfs.exists("shaders/genericimage4.vert")
        self.vfs = CompositeVFS(mounts: [SceneMount(source: vfs), BuiltinAssetsProvider()])
    }
    func json(_ path: String, layer: SceneLayer, effect: SceneEffect? = nil) throws -> SceneBag {
        let resolved = resolveFirstCached([path], key: "json:\(path)") ?? vfs.resolveWorkshopAsset(path) ?? path
        let key = JSONKey(layer: layer.id, effect: effect.map(ObjectIdentifier.init), path: resolved)
        if let existing = documents[key] { return existing }
        let raw = try JSONDecoder().decode(SceneFields.self, from: VFSPath.stripUTF8BOM(try vfs.readData(resolved)))
        let bag = SceneBag(raw)
        try bridge.bind(bag, layer: layer, effect: effect, vfs: vfs)
        documents[key] = bag
        return bag
    }
    func imageSource(_ layer: SceneLayer) throws -> SceneImageSource {
        let assetRev = layer.bag.assetRevision
        if let cached = imageSourceCache[layer.id],
           cached.layerRevision == assetRev,
           cached.descriptorRevision == (cached.descriptorBag?.revision ?? 0) {
            return cached.source
        }
        let f = layer.bag.fields
        var result = SceneImageSource(material: f["material"]?.text)
        let path = f["model"]?.text ?? f["image"]?.text ?? f["fullscreen"]?.text
        var mesh = f["puppet"]?.text
        var descriptorBag: SceneBag?
        if let path, path.lowercased().hasSuffix(".json") {
            let bag = try json(path, layer: layer)
            descriptorBag = bag
            let d = bag.fields
            result.descriptor = d; result.material = result.material ?? d["material"]?.text
            result.texture = d["texture"]?.text
            mesh = mesh ?? d["puppet"]?.text ?? d["model"]?.text
        } else if let path, path.lowercased().hasSuffix(".mdl") {
            mesh = mesh ?? path
        } else if let path, !path.isEmpty {
            result.texture = path
        }
        if let mesh {
            let skeleton = f["skeleton"]?.text ?? result.descriptor["skeleton"]?.text
            let tracks = f.entries("animationlayers").compactMap { $0["file"]?.text }.filter {
                $0.lowercased().hasSuffix(".mdla")
            }
            result.model = try model(mesh, skeleton: skeleton, tracks: tracks)
        }
        imageSourceCache[layer.id] = ImageSourceCacheEntry(
            layerRevision: assetRev,
            descriptorBag: descriptorBag,
            descriptorRevision: descriptorBag?.revision ?? 0,
            source: result)
        return result
    }
    func vfsExistsCached(_ path: String) -> Bool {
        if let hit = vfsExistsCache[path] { return hit }
        let found = vfs.exists(path)
        vfsExistsCache[path] = found
        return found
    }
    func resolveFirstCached(_ candidates: [String], key: String) -> String? {
        if let hit = resolvedPathCache[key] { return hit.isEmpty ? nil : hit }
        let found = candidates.first(where: vfsExistsCached)
            ?? candidates.lazy.compactMap { self.vfs.resolveWorkshopAsset($0) }.first
        resolvedPathCache[key] = found ?? ""
        return found
    }
    func texture(_ name: String, at time: Double = 0) throws -> SceneTexture {
        try sequence(name).sample(time)
    }
    func sequence(_ name: String) throws -> AnimatedTexture {
        if let cached = textures[name] { return cached }
        let directPath = resolveFirstCached([name, "materials/\(name)", "materials/\(name).tex", "\(name).tex"], key: "tex:\(name)")
        let path: String
        if let directPath {
            path = directPath
        } else {
            let lower = name.lowercased()
            let fallback: String?
            if lower.contains("shaft") || lower.contains("ray") || lower.contains("sunbeam") {
                fallback = "materials/particle/light/light_shafts_6.tex"
            } else if lower.contains("beam") || lower.contains("ribbon") || lower.contains("trail") || lower.contains("streak") {
                fallback = "materials/particle/beam/beam_1.tex"
            } else if lower.contains("debris") || lower.contains("ash") || lower.contains("flake") || lower.contains("cinder") {
                fallback = "materials/particle/debris/debris1.tex"
            } else if lower.contains("petal") || lower.contains("leaf") || lower.contains("leaves") || lower.contains("sakura") || lower.contains("blossom") {
                fallback = "materials/particle/nature/rosepetals.tex"
            } else if lower.contains("fog") || lower.contains("mist") || lower.contains("smoke") || lower.contains("vapor") {
                fallback = lower.contains("3") ? "materials/particle/fog/fog3.tex" : "materials/particle/fog/fog1.tex"
            } else if lower.contains("fire") || lower.contains("flame") || lower.contains("torch") {
                fallback = "materials/particle/fire/fire1.tex"
            } else if lower.contains("drop") || lower.contains("rain") || lower.contains("tear") {
                fallback = "materials/particle/drop.tex"
            } else if lower.contains("halo_2") || lower.contains("spark") || lower.contains("star") {
                fallback = "materials/particle/halo_2.tex"
            } else if lower.contains("halo") || lower.contains("glow") || lower.contains("flare") || lower.contains("orb") || lower.contains("bokeh") {
                fallback = "materials/particle/halo.tex"
            } else if lower.contains("noflow") {
                fallback = "materials/util/noflow.tex"
            } else if lower.contains("noise") || lower.contains("grain") || lower.contains("cloud") {
                fallback = "materials/util/noise.tex"
            } else if lower.contains("normal") || lower.contains("bump") {
                fallback = "materials/util/normal.tex"
            } else if lower.hasPrefix("particle/") || lower.contains("/particle/") {
                fallback = "materials/particle/soft.tex"
            } else if lower.hasPrefix("util/") || lower.hasPrefix("masks/") || lower.hasPrefix("effects/") {
                fallback = "materials/util/white.tex"
            } else {
                fallback = nil
            }
            guard let fallback, vfsExistsCached(fallback) else { throw KabeError.fileNotFound(name) }
            path = fallback
        }
        let result: AnimatedTexture
        let sourceByteCount: Int
        if path.lowercased().hasSuffix(".tex") {
            let decoded = try autoreleasepool { () throws -> (AnimatedTexture, Int) in
                let data = try vfs.readData(path)
                let tex = try TexParser.parse(data)
                let animated: AnimatedTexture
                if let mp4 = tex.embeddedVideoData {
                    let player = VideoWallpaperController(configuration: .init(isMuted: true))
                    try player.load(data: mp4, fileExtension: "mp4")
                    try player.play()
                    animated = try AnimatedTexture(images: [texture("util/black")], sprite: nil, video: player)
                } else {
                    let sampler = device.makeSamplerState(descriptor: TexMetalUploader.samplerDescriptor(for: tex.flags))
                    let lowerPath = path.lowercased()
                    let uploadCap: Int? =
                        tex.animation == nil && [.rgba8888, .rg88, .r8].contains(tex.format)
                        ? (lowerPath.contains("masks/") ? 1024 : 2048) : nil
                    let images = try tex.images.indices.map { i -> SceneTexture in
                        var image = try SceneTexture(
                            TexMetalUploader.upload(
                                tex, imageIndex: i, device: device, maxDimension: uploadCap,
                                allowChannelCompression: true))
                        image.logicalSize = [Float(tex.imageWidth), Float(tex.imageHeight)]
                        let sourceWidth = Float(max(1, tex.images[i].first?.width ?? image.texture.width))
                        let sourceHeight = Float(max(1, tex.images[i].first?.height ?? image.texture.height))
                        let uploadedWidth = Float(max(1, image.texture.width))
                        let uploadedHeight = Float(max(1, image.texture.height))
                        let resolutionLogical = SIMD2<Float>(
                            image.logicalSize.x * uploadedWidth / sourceWidth,
                            image.logicalSize.y * uploadedHeight / sourceHeight)
                        if image.texture.width != Int(sourceWidth) || image.texture.height != Int(sourceHeight) {
                            image.resolutionLogicalSize = resolutionLogical
                        }
                        image.uv.columns.0.x = min(1, resolutionLogical.x / uploadedWidth)
                        image.uv.columns.1.y = min(1, resolutionLogical.y / uploadedHeight)
                        image.sampler = sampler
                        return image
                    }
                    guard !images.isEmpty else { throw KabeError.invalidFormat("Empty TEX: \(path)") }
                    animated = AnimatedTexture(images: images, sprite: tex.animation, video: nil)
                }
                return (animated, data.count)
            }
            result = decoded.0
            sourceByteCount = decoded.1
        } else {
            let data = try vfs.readData(path)
            sourceByteCount = data.count
            let t = try MTKTextureLoader(device: device).newTexture(data: data, options: [.SRGB: false])
            result = AnimatedTexture(images: [SceneTexture(t)], sprite: nil, video: nil)
        }
        textures[name] = result
        if sourceByteCount > 1024 * 1024 { malloc_zone_pressure_relief(malloc_default_zone(), 0) }
        return result
    }

    func model(_ path: String, skeleton: String?, tracks: [String]) throws -> SceneModel {
        let base = (path as NSString).deletingPathExtension
        var files = tracks
        if files.isEmpty, vfsExistsCached(base + ".mdla") { files.append(base + ".mdla") }
        let key = MeshKey(path: path, skeleton: skeleton ?? base + ".mdls", clips: files)
        if let model = models[key] { return model }
        let file = try MdlParser.parse(vfs.readData(path))
        let skel =
            try skeleton != nil || vfsExistsCached(key.skeleton)
            ? MdlParser.parseSkeleton(vfs.readData(key.skeleton)) : file.skeleton
        var clips = file.animations, loaded = Set<String>()
        for name in files where loaded.insert(name).inserted {
            clips += try MdlParser.parseAnimations(vfs.readData(name), meshCount: file.meshes.count)
        }
        guard (skel?.bones.count ?? 0) <= 128 else { throw KabeError.resourceLimitExceeded("ShaderABI supports 128 bones") }
        let meshes = try file.meshes.filter { !$0.indices.isEmpty }.map { mesh in
            let skinned = mesh.vertexFormat & 0x1800000 != 0
            let vertices = try mesh.vertices.map { v in
                var indices = v.boneIndices
                for i in 0..<4 {
                    if v.boneWeights[i] == 0 {
                        indices[i] = 0
                    } else if indices[i] >= skel?.bones.count ?? 0 {
                        throw KabeError.invalidFormat("Missing bone in \(path)")
                    }
                }
                return KabeShaderVertex(
                    position: v.position, normal: v.normal, texCoord: v.uv, boneIndices: indices, boneWeights: v.boneWeights)
            }
            return try SceneMesh(
                vertices: buffer(vertices, device), indices: buffer(mesh.indices, device),
                count: mesh.indices.count, material: mesh.materialPaths.first, skinned: skinned)
        }
        var attachmentsByName: [String: MdlAttachment] = [:]
        for attachment in file.attachments {
            attachmentsByName[attachment.name] = attachment
            attachmentsByName[attachment.name.lowercased()] = attachment
        }
        let model = SceneModel(meshes: meshes, skeleton: skel, animations: clips, attachments: attachmentsByName)
        models[key] = model
        return model
    }
    func setVideosPaused(_ paused: Bool) {
        for t in textures.values {
            if paused { t.video?.pause() } else { try? t.video?.play() }
        }
    }
    func stopVideos() {
        for t in textures.values {
            t.video?.stop()
        }
    }
    deinit { stopVideos() }
}

func buffer<T>(_ values: [T], _ device: any MTLDevice) throws -> any MTLBuffer {
    try values.withUnsafeBytes {
        guard let address = $0.baseAddress, !$0.isEmpty,
            let buffer = device.makeBuffer(bytes: address, length: $0.count, options: .storageModeShared)
        else {
            throw KabeError.resourceLimitExceeded("Metal buffer allocation")
        }
        return buffer
    }
}

struct EffectFBOSpec: Equatable {
    var scale: Float = 1
    var fit: Int = 0
    var format: MTLPixelFormat?

    func resolvedSize(sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int) {
        if fit > 0 {
            let longest = max(1, max(sourceWidth, sourceHeight))
            let ratio = Float(fit) / Float(longest)
            return (
                width: max(1, Int((Float(sourceWidth) * ratio).rounded())),
                height: max(1, Int((Float(sourceHeight) * ratio).rounded()))
            )
        }
        let s = max(1, scale)
        return (
            width: max(1, Int(Float(sourceWidth) / s)),
            height: max(1, Int(Float(sourceHeight) / s))
        )
    }

    static func parseFormat(_ raw: String?) -> MTLPixelFormat? {
        guard let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !lower.isEmpty else {
            return nil
        }
        switch lower {
        case "rgba8888", "argb8888", "bgra8888", "rgba8":
            return .rgba8Unorm
        case "rgba16161616f", "rgba16f", "rgba16float":
            return .rgba16Float
        case "r8":
            return .r8Unorm
        case "rg88":
            return .rg8Unorm
        default:
            return nil
        }
    }
}

struct EffectPassPlan: Equatable {
    var passes: [ScenePass]
    var fbos: [String: EffectFBOSpec]
}

struct ScenePass: Equatable {
    var shader: String
    var combos: [String: Int] = [:]
    var constants: SceneFields = [:]
    var textures: [ShaderValue] = []
    var blend = "normal"
    var depthTest = true
    var target: String?
    var targetScale: Float = 1
    var targetFit: Int = 0
    var targetFormat: MTLPixelFormat?
    var bindings: [Int: String] = [:]

    mutating func override(_ f: SceneFields) {
        shader = f.get("shader", shader); blend = f.get("blending", blend)
        if let dt = f["depthtest"]?.text?.lowercased() {
            depthTest = dt != "disabled" && dt != "false" && dt != "0"
        }
        target = f["target"]?.text ?? target
        for binding in f.entries("bind") {
            if let slot = binding["index"].flatMap(Int.decodeSceneValue), (0..<16).contains(slot) {
                bindings[slot] = binding["name"]?.text
            }
        }
        combos.merge(f["combos"]?.fields.compactMapValues(Int.decodeSceneValue) ?? [:]) { _, new in new }
        constants.merge(f["constantshadervalues"]?.fields ?? [:]) { _, new in new }
        for (i, v) in (f["textures"]?.list ?? []).prefix(16).enumerated() {
            if textures.count <= i { textures.append(v) } else if v != .null { textures[i] = v }
        }
    }
}

extension SceneResources {
    func meshPasses(_ mesh: SceneMesh, material: String?, layer: SceneLayer) throws -> [ScenePass] {
        let path = material ?? mesh.material.flatMap { $0.isEmpty ? nil : $0 }
        let assetRev = layer.bag.assetRevision
        let key = MeshPassCacheKey(layer: layer.id, material: path ?? "", skinned: mesh.skinned)
        if let cached = meshPassCache[key],
           cached.layerRevision == assetRev,
           cached.materialRevision == (cached.materialBag?.revision ?? 0) {
            return cached.passes
        }
        let resolved = try passesWithMaterial(material: path, defaultShader: "generic3d", layer: layer)
        let result = resolved.passes.map {
            var pass = $0
            pass.override(layer.bag.fields)
            if mesh.skinned {
                pass.combos["SKINNING"] = 1
                if (pass.shader == "genericimage2" && builtinImageVertex)
                    || (["genericimage", "genericimage1", "genericimage3", "genericimage4"].contains(pass.shader) && builtinImage4Vertex) {
                    pass.shader = "#puppet"
                }
            }
            if pass.shader == "generic3d", builtinLighting { pass.shader = "#lit" }
            return pass
        }
        meshPassCache[key] = MeshPassCacheEntry(
            layerRevision: assetRev,
            materialBag: resolved.materialBag,
            materialRevision: resolved.materialBag?.revision ?? 0,
            passes: result)
        return result
    }
    func passes(material: String?, defaultShader: String, layer: SceneLayer, effect: SceneEffect? = nil) throws -> [ScenePass] {
        try passesWithMaterial(material: material, defaultShader: defaultShader, layer: layer, effect: effect).passes
    }
    func passesWithMaterial(
        material: String?, defaultShader: String, layer: SceneLayer, effect: SceneEffect? = nil
    ) throws -> (materialBag: SceneBag?, passes: [ScenePass]) {
        guard let material, !material.isEmpty else { return (nil, [.init(shader: defaultShader)]) }
        let path = resolveFirstCached([material, "materials/\(material).json"], key: "mat:\(material)") ?? material
        let bag = try json(path, layer: layer, effect: effect)
        let key = PassCacheKey(material: material, defaultShader: defaultShader, layer: layer.id, effect: effect.map(ObjectIdentifier.init))
        if let cached = passCache[key], cached.revision == bag.revision { return (bag, cached.passes) }
        let definitions = bag.fields.entries("passes")
        guard !definitions.isEmpty else { throw KabeError.invalidFormat("No passes in \(path)") }
        let result = definitions.map {
            var pass = ScenePass(shader: defaultShader); pass.override($0); return pass
        }
        passCache[key] = PassCacheEntry(revision: bag.revision, passes: result)
        return (bag, result)
    }
    func layerPasses(material: String?, defaultShader: String, layer: SceneLayer) throws -> [ScenePass] {
        let assetRev = layer.bag.assetRevision
        let key = LayerPassCacheKey(material: material ?? "", defaultShader: defaultShader, layer: layer.id)
        if let cached = layerPassCache[key],
           cached.layerRevision == assetRev,
           cached.materialRevision == (cached.materialBag?.revision ?? 0) {
            return cached.result
        }
        let resolved = try passesWithMaterial(material: material, defaultShader: defaultShader, layer: layer)
        let base = resolved.passes
        let f = layer.bag.fields
        var input: SceneFields = [:]
        for key in ["shader", "blending", "target", "bind", "combos", "constantshadervalues", "textures", "passes"] {
            input[key] = f[key]
        }
        if let cached = layerPassCache[key], cached.input == input, cached.base == base {
            layerPassCache[key] = LayerPassCacheEntry(
                input: input, base: base, result: cached.result,
                layerRevision: assetRev,
                materialBag: resolved.materialBag,
                materialRevision: resolved.materialBag?.revision ?? 0)
            return cached.result
        }
        var result = base
        for (i, override) in f.entries("passes").enumerated() where result.indices.contains(i) { result[i].override(override) }
        if !result.isEmpty { result[0].override(f) }
        layerPassCache[key] = LayerPassCacheEntry(
            input: input, base: base, result: result,
            layerRevision: assetRev,
            materialBag: resolved.materialBag,
            materialRevision: resolved.materialBag?.revision ?? 0)
        return result
    }
    func effects(_ effect: SceneEffect, layer: SceneLayer) throws -> [ScenePass] {
        try effectPlan(effect, layer: layer).passes
    }
    func effectPlan(_ effect: SceneEffect, layer: SceneLayer) throws -> EffectPassPlan {
        let file = effect.bag.get("file", "")
        let path = resolveFirstCached([file, "effects/\(file)/effect.json"], key: "eff:\(file)") ?? "effects/\(file)/effect.json"
        let definitionBag = try json(path, layer: layer, effect: effect)
        let key = EffectPassCacheKey(layer: layer.id, effect: ObjectIdentifier(effect))
        if let cached = effectPassCache[key],
           cached.effectRevision == effect.bag.revision,
           cached.definitionRevision == cached.definitionBag.revision,
           cached.materialDependencies.allSatisfy({ $0.revision == $0.bag.revision }) {
            return cached.plan
        }
        let definition = definitionBag.fields
        let entries = definition.entries("passes")
        let overrides = effect.bag.fields.entries("passes")
        var fboSpecs: [String: EffectFBOSpec] = [:]
        for fbo in definition.entries("fbos") {
            guard let name = fbo["name"]?.text, !name.isEmpty else { continue }
            fboSpecs[name] = EffectFBOSpec(
                scale: max(1, fbo.get("scale", Float(1))),
                fit: max(0, fbo.get("fit", 0)),
                format: EffectFBOSpec.parseFormat(fbo["format"]?.text)
            )
        }
        var result: [ScenePass] = []
        var materialBags: [ObjectIdentifier: SceneBag] = [:]
        for entry in entries {
            let resolved = try passesWithMaterial(
                material: entry["material"]?.text, defaultShader: "passthrough", layer: layer, effect: effect)
            if let bag = resolved.materialBag {
                materialBags[ObjectIdentifier(bag)] = bag
            }
            var passes = resolved.passes
            for i in passes.indices {
                passes[i].override(entry)
                if overrides.indices.contains(result.count) { passes[i].override(overrides[result.count]) }
                if let target = passes[i].target, let spec = fboSpecs[target] {
                    passes[i].targetScale = spec.scale
                    passes[i].targetFit = spec.fit
                    passes[i].targetFormat = spec.format
                }
                passes[i].constants.merge(effect.bag.fields) { _, new in new }
                result.append(passes[i])
            }
        }
        let plan = EffectPassPlan(passes: result, fbos: fboSpecs)
        effectPassCache[key] = EffectPassCacheEntry(
            effectRevision: effect.bag.revision,
            definitionBag: definitionBag,
            definitionRevision: definitionBag.revision,
            materialDependencies: materialBags.values.map { BagRevisionDependency(bag: $0, revision: $0.revision) },
            plan: plan)
        return plan
    }
}
