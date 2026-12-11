import Foundation
import KabeCore
import KabeShader
@preconcurrency import Metal
import simd

/// Fixed 16-slot inline texture binding table avoiding per-draw Dictionary allocations and hashing.
struct SceneTextureSlots {
    var t0: SceneTexture?, t1: SceneTexture?, t2: SceneTexture?, t3: SceneTexture?
    var t4: SceneTexture?, t5: SceneTexture?, t6: SceneTexture?, t7: SceneTexture?
    var t8: SceneTexture?, t9: SceneTexture?, t10: SceneTexture?, t11: SceneTexture?
    var t12: SceneTexture?, t13: SceneTexture?, t14: SceneTexture?, t15: SceneTexture?

    @inline(__always)
    subscript(index: Int) -> SceneTexture? {
        get {
            switch index {
            case 0: return t0; case 1: return t1; case 2: return t2; case 3: return t3
            case 4: return t4; case 5: return t5; case 6: return t6; case 7: return t7
            case 8: return t8; case 9: return t9; case 10: return t10; case 11: return t11
            case 12: return t12; case 13: return t13; case 14: return t14; case 15: return t15
            default: return nil
            }
        }
        set {
            switch index {
            case 0: t0 = newValue; case 1: t1 = newValue; case 2: t2 = newValue; case 3: t3 = newValue
            case 4: t4 = newValue; case 5: t5 = newValue; case 6: t6 = newValue; case 7: t7 = newValue
            case 8: t8 = newValue; case 9: t9 = newValue; case 10: t10 = newValue; case 11: t11 = newValue
            case 12: t12 = newValue; case 13: t13 = newValue; case 14: t14 = newValue; case 15: t15 = newValue
            default: break
            }
        }
    }

    init() {}

    init(_ dict: [Int: SceneTexture]) {
        for (slot, tex) in dict {
            self[slot] = tex
        }
    }
}

struct SceneFrameUniforms {
    var time: Float = 0, dt: Float = 0, daytime: Float = 0
    var screen = SIMD2<Float>.one, pointer = SIMD2<Float>(repeating: 0.5), last = SIMD2<Float>(repeating: 0.5)
    var pointerState = SIMD4<Float>.zero
    var audio = AudioSpectrumSnapshot.silent
    var model = matrix_identity_float4x4, view = matrix_identity_float4x4, projection = matrix_identity_float4x4

    enum FieldKind {
        case model, modelInverse, normalModel, view, projection, viewProjection, mvp, mvpInverse
        case effectModel, effectMvp, effectMvpInverse, effectTextureMvp, effectTextureMvpInverse, layerModel
        case time, dt, daytime, screen, texelSize, texelSizeHalf, pointer, last, parallax, pointerState
        case texResolution(Int), texRotation(Int), texTranslation(Int), texel(Int), mipMapInfo(Int)
        case audio(count: Int, left: Bool, size: Int)
    }

    struct FieldSlot {
        let offset: Int
        let kind: FieldKind
    }

    struct CompiledSubset {
        let fields: [FieldSlot]
        let needsModelInverse: Bool
        let needsNormalModel: Bool
        let needsMVP: Bool
        let needsMVPInverse: Bool
        let needsEffectTextureMVP: Bool
        let needsEffectTextureMVPInverse: Bool
    }

    private static let compiledFieldsByName: [String: FieldSlot] = {
        var map: [String: FieldSlot] = [:]
        for f in ShaderABI.globalFields {
            if let slot = makeSlot(f) { map[f.name] = slot }
        }
        return map
    }()

    private static func makeSlot(_ f: UniformField) -> FieldSlot? {
        let kind: FieldKind?
        switch f.name {
        case "g_ModelMatrix": kind = .model
        case "g_ModelMatrixInverse": kind = .modelInverse
        case "g_NormalModelMatrix": kind = .normalModel
        case "g_ViewMatrix": kind = .view
        case "g_ProjectionMatrix": kind = .projection
        case "g_ViewProjectionMatrix": kind = .viewProjection
        case "g_ModelViewProjectionMatrix": kind = .mvp
        case "g_ModelViewProjectionMatrixInverse": kind = .mvpInverse
        case "g_EffectTextureProjectionMatrix": kind = .effectTextureMvp
        case "g_EffectTextureProjectionMatrixInverse": kind = .effectTextureMvpInverse
        case "g_EffectModelMatrix": kind = .effectModel
        case "g_EffectModelViewProjectionMatrix": kind = .effectMvp
        case "g_EffectModelViewProjectionMatrixInverse": kind = .effectMvpInverse
        case "g_LayerModelMatrix": kind = .layerModel
        case "g_Time": kind = .time
        case "g_Frametime", "g_FrameTime": kind = .dt
        case "g_Daytime": kind = .daytime
        case "g_Screen": kind = .screen
        case "g_TexelSize": kind = .texelSize
        case "g_TexelSizeHalf": kind = .texelSizeHalf
        case "g_PointerPosition": kind = .pointer
        case "g_PointerPositionLast": kind = .last
        case "g_ParallaxPosition": kind = .parallax
        case "g_PointerState": kind = .pointerState
        default:
            if f.name.hasPrefix("g_Texture"), let i = f.name.dropFirst(9).first?.wholeNumberValue {
                if f.name.hasSuffix("Resolution") { kind = .texResolution(i) }
                else if f.name.hasSuffix("Rotation") { kind = .texRotation(i) }
                else if f.name.hasSuffix("Translation") { kind = .texTranslation(i) }
                else if f.name.hasSuffix("Texel") { kind = .texel(i) }
                else { kind = .mipMapInfo(i) }
            } else if let count = f.arrayCount {
                kind = .audio(count: count, left: f.name.hasSuffix("Left"), size: f.size)
            } else {
                kind = nil
            }
        }
        return kind.map { FieldSlot(offset: f.offset, kind: $0) }
    }

    private static let compiledFields: [FieldSlot] = ShaderABI.globalFields.compactMap(makeSlot)

    static let allFieldsSubset: CompiledSubset = makeSubset(compiledFields)

    static func subset(for globalNames: Set<String>) -> CompiledSubset {
        let slots = globalNames.compactMap { compiledFieldsByName[$0] }.sorted { $0.offset < $1.offset }
        return makeSubset(slots)
    }

    private static func makeSubset(_ slots: [FieldSlot]) -> CompiledSubset {
        var needsModelInverse = false, needsNormalModel = false, needsMVP = false, needsMVPInverse = false
        var needsEffectTextureMVP = false, needsEffectTextureMVPInverse = false
        for slot in slots {
            switch slot.kind {
            case .modelInverse: needsModelInverse = true
            case .normalModel: needsNormalModel = true
            case .mvp, .effectMvp: needsMVP = true
            case .mvpInverse, .effectMvpInverse: needsMVP = true; needsMVPInverse = true
            case .effectTextureMvp: needsEffectTextureMVP = true
            case .effectTextureMvpInverse: needsEffectTextureMVP = true; needsEffectTextureMVPInverse = true
            default: break
            }
        }
        return CompiledSubset(
            fields: slots, needsModelInverse: needsModelInverse, needsNormalModel: needsNormalModel,
            needsMVP: needsMVP, needsMVPInverse: needsMVPInverse,
            needsEffectTextureMVP: needsEffectTextureMVP, needsEffectTextureMVPInverse: needsEffectTextureMVPInverse)
    }

    func write(into dst: UnsafeMutableRawBufferPointer, textures: [Int: SceneTexture]) {
        write(
            into: dst, textures: SceneTextureSlots(textures), subset: Self.allFieldsSubset,
            transformOverride: nil, useIdentityViewProjection: false, effectLayerTransform: nil)
    }

    func write(
        into dst: UnsafeMutableRawBufferPointer,
        textures: SceneTextureSlots,
        subset: CompiledSubset,
        transformOverride: simd_float4x4?,
        useIdentityViewProjection: Bool,
        effectLayerTransform: simd_float4x4? = nil
    ) {
        guard let base = dst.baseAddress else { return }
        let m: simd_float4x4
        let v: simd_float4x4
        let p: simd_float4x4
        if useIdentityViewProjection {
            m = matrix_identity_float4x4
            v = matrix_identity_float4x4
            p = matrix_identity_float4x4
        } else {
            m = transformOverride ?? model
            v = view
            p = projection
        }
        let viewProjection = useIdentityViewProjection ? matrix_identity_float4x4 : (p * v)
        let mvp = subset.needsMVP ? (useIdentityViewProjection ? matrix_identity_float4x4 : (viewProjection * m)) : matrix_identity_float4x4
        let mvpInv = subset.needsMVPInverse ? mvp.inverse : matrix_identity_float4x4
        let effectTexMVP: simd_float4x4
        if subset.needsEffectTextureMVP {
            if let effectLayerTransform {
                effectTexMVP = (projection * view) * effectLayerTransform
            } else {
                effectTexMVP = useIdentityViewProjection ? matrix_identity_float4x4 : (viewProjection * m)
            }
        } else {
            effectTexMVP = matrix_identity_float4x4
        }
        let effectTexMVPInv = subset.needsEffectTextureMVPInverse ? effectTexMVP.inverse : matrix_identity_float4x4
        let modelInv = subset.needsModelInverse ? m.inverse : matrix_identity_float4x4
        let normalModel: simd_float3x3
        if subset.needsNormalModel {
            let upper = simd_float3x3(
                SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
            normalModel = upper.inverse.transpose
        } else {
            normalModel = matrix_identity_float3x3
        }
        @inline(__always) func put<T>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value) { base.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        }
        for slot in subset.fields {
            switch slot.kind {
            case .model: put(m, at: slot.offset)
            case .modelInverse: put(modelInv, at: slot.offset)
            case .normalModel: put(normalModel, at: slot.offset)
            case .view: put(v, at: slot.offset)
            case .projection: put(p, at: slot.offset)
            case .viewProjection: put(viewProjection, at: slot.offset)
            case .mvp: put(mvp, at: slot.offset)
            case .mvpInverse: put(mvpInv, at: slot.offset)
            case .effectModel: put(effectLayerTransform ?? m, at: slot.offset)
            case .effectMvp: put(mvp, at: slot.offset)
            case .effectMvpInverse: put(mvpInv, at: slot.offset)
            case .effectTextureMvp: put(effectTexMVP, at: slot.offset)
            case .effectTextureMvpInverse: put(effectTexMVPInv, at: slot.offset)
            case .layerModel: put(effectLayerTransform ?? m, at: slot.offset)
            case .time: put(time, at: slot.offset)
            case .dt: put(dt, at: slot.offset)
            case .daytime: put(daytime, at: slot.offset)
            case .screen: put(SIMD3(screen, screen.x / max(screen.y, 0.00001)), at: slot.offset)
            case .texelSize: put(SIMD2(1 / screen.x, 1 / screen.y), at: slot.offset)
            case .texelSizeHalf: put(SIMD2(0.5 / screen.x, 0.5 / screen.y), at: slot.offset)
            case .pointer: put(SIMD2<Float>(pointer.x, 1 - pointer.y), at: slot.offset)
            case .last: put(SIMD2<Float>(last.x, 1 - last.y), at: slot.offset)
            case .parallax: put(SIMD2<Float>(repeating: 0.5), at: slot.offset)
            case .pointerState: put(pointerState, at: slot.offset)
            case .texResolution(let i):
                put(textures[i]?.resolution ?? .one, at: slot.offset)
            case .texRotation(let i):
                let uv = textures[i]?.spriteUV ?? matrix_identity_float3x3
                put(SIMD4(uv[0].x, uv[0].y, uv[1].x, uv[1].y), at: slot.offset)
            case .texTranslation(let i):
                let uv = textures[i]?.uv ?? matrix_identity_float3x3
                put(SIMD2(uv[2].x, uv[2].y), at: slot.offset)
            case .texel(let i):
                let texture = textures[i]?.texture
                let w = Float(texture?.width ?? 1), h = Float(texture?.height ?? 1)
                put(SIMD4(1 / w, 1 / h, w, h), at: slot.offset)
            case .mipMapInfo(let i):
                put(Float(textures[i]?.texture.mipmapLevelCount ?? 1), at: slot.offset)
            case .audio(let count, let left, let size):
                let samples: [Float]
                switch count {
                case 16: samples = left ? audio.left16 : audio.right16
                case 32: samples = left ? audio.left32 : audio.right32
                default: samples = left ? audio.left64 : audio.right64
                }
                samples.withUnsafeBytes {
                    if let src = $0.baseAddress {
                        base.advanced(by: slot.offset).copyMemory(from: src, byteCount: min($0.count, size))
                    }
                }
            }
        }
    }

    func bytes(_ textures: [Int: SceneTexture]) -> Data {
        var data = Data(count: ShaderABI.globalBufferSize)
        data.withUnsafeMutableBytes { write(into: $0, textures: textures) }
        return data
    }
}

final class SceneNumericStringCache: @unchecked Sendable {
    static let shared = SceneNumericStringCache()
    private static let capacity = 4096
    private let lock = NSLock()
    private var values: [String: [Double]] = [:]

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return values.count
    }

    func numbers(for string: String) -> [Double] {
        lock.lock()
        if let cached = values[string] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let parsed = Self.parse(string)
        lock.lock()
        if let cached = values[string] {
            lock.unlock()
            return cached
        }
        if values.count >= Self.capacity {
            values.removeAll(keepingCapacity: true)
        }
        values[string] = parsed
        lock.unlock()
        return parsed
    }

    private static func parse(_ string: String) -> [Double] {
        var result: [Double] = []
        var usedContiguousStorage = false
        string.utf8.withContiguousStorageIfAvailable { buffer in
            usedContiguousStorage = true
            var index = 0
            while index < buffer.count {
                while index < buffer.count {
                    let byte = buffer[index]
                    if byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 44 { index += 1 } else { break }
                }
                let start = index
                while index < buffer.count {
                    let byte = buffer[index]
                    if byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 44 { break }
                    index += 1
                }
                if index > start, let token = String(bytes: buffer[start..<index], encoding: .utf8),
                   let value = Double(token), value.isFinite {
                    result.append(value)
                }
            }
        }
        if !usedContiguousStorage {
            result = string.split { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "," }
                .compactMap { Double($0) }.filter(\.isFinite)
        }
        return result
    }
}

extension ShaderValue {
    var cachedSceneNumbers: [Double] {
        switch base {
        case .number(let number): return number.isFinite ? [number] : []
        case .bool(let value): return [value ? 1 : 0]
        case .string(let string): return SceneNumericStringCache.shared.numbers(for: string)
        case .array(let values): return values.flatMap(\.cachedSceneNumbers)
        default: return []
        }
    }
}

func writeMaterialBytes(_ reflection: ShaderReflection, _ constants: SceneFields, into dst: UnsafeMutableRawBufferPointer) {
    guard let base = dst.baseAddress else { return }
    memset(base, 0, min(dst.count, reflection.materialBufferSize))
    for f in reflection.materialUniforms {
        let alias = f.metadata["material"]?.text ?? f.name
        let builtinFallback: ShaderValue?
        switch f.name {
        case "g_Color4": builtinFallback = .string("1 1 1 1")
        case "g_Color": builtinFallback = .string("1 1 1")
        case "g_Alpha", "g_Brightness", "g_Overbright": builtinFallback = .number(1)
        default: builtinFallback = nil
        }
        guard let raw = constants[f.name] ?? constants[alias] ?? f.defaultValue ?? builtinFallback else { continue }
        let type = f.type.rawValue
        let lanes = type.last?.wholeNumberValue ?? 1, matrix = type.hasPrefix("mat")
        let columns = matrix ? lanes : 1, count = f.arrayCount ?? 1
        // Fast path for single scalar uniform (avoids array allocation + string split)
        if count == 1, columns == 1, lanes == 1 {
            let val: Double?
            switch raw.base {
            case .number(let x): val = x.isFinite ? x : nil
            case .bool(let b): val = b ? 1 : 0
            default: val = raw.cachedSceneNumbers.first
            }
            guard let v = val else { continue }
            let bits: UInt32
            if type.hasPrefix("i") || type.hasPrefix("b") {
                bits = UInt32(bitPattern: Int32(min(Double(Int32.max), max(Double(Int32.min), v))))
            } else if type.hasPrefix("u") {
                bits = UInt32(min(Double(UInt32.max), max(0, v)))
            } else {
                bits = Float(v).bitPattern
            }
            dst.storeBytes(of: bits, toByteOffset: f.offset, as: UInt32.self)
            continue
        }
        let n = raw.cachedSceneNumbers
        let stride = f.size / count
        for i in 0..<count {
            for col in 0..<columns {
                for row in 0..<lanes {
                    let j = (i * columns + col) * lanes + row
                    guard j < n.count, n[j].isFinite else { continue }
                    let offset = f.offset + i * stride + col * 16 + row * 4
                    let bits: UInt32
                    if type.hasPrefix("i") || type.hasPrefix("b") {
                        bits = UInt32(bitPattern: Int32(min(Double(Int32.max), max(Double(Int32.min), n[j]))))
                    } else if type.hasPrefix("u") {
                        bits = UInt32(min(Double(UInt32.max), max(0, n[j])))
                    } else {
                        bits = Float(n[j]).bitPattern
                    }
                    dst.storeBytes(of: bits, toByteOffset: offset, as: UInt32.self)
                }
            }
        }
    }
}

func materialBytes(_ reflection: ShaderReflection, _ constants: SceneFields) -> Data {
    var data = Data(count: reflection.materialBufferSize)
    data.withUnsafeMutableBytes { writeMaterialBytes(reflection, constants, into: $0) }
    return data
}

struct SceneProgramKey: Hashable {
    let shader: String
    let combos: [String: Int]
    init(_ p: ScenePass) { shader = p.shader; combos = p.combos }
    init(shader: String, combos: [String: Int]) { self.shader = shader; self.combos = combos }
}

final class SceneGPU {
    enum BlendPreset: UInt8, Hashable {
        case none = 0
        case alpha = 1
        case additive = 2
    }
    struct Pipeline {
        let state: any MTLRenderPipelineState
        let reflection: ShaderReflection
        let textureDefaults: [Int: String]
        let globalSubset: SceneFrameUniforms.CompiledSubset
        let usesMaterialBuffer: Bool
        init(state: any MTLRenderPipelineState, reflection: ShaderReflection, textureDefaults: [Int: String]) {
            self.state = state
            self.reflection = reflection
            self.textureDefaults = textureDefaults
            self.globalSubset = SceneFrameUniforms.subset(for: reflection.globalUniforms)
            self.usesMaterialBuffer = !reflection.materialUniforms.isEmpty
        }
    }
    private struct Functions {
        let vertex, fragment: any MTLFunction
        let reflection: ShaderReflection
        let textureDefaults: [Int: String]
        let cacheKey: String
    }
    private struct TextureMeta {
        let combos: [Int: String]
        let defaults: [Int: String]
    }
    private struct Key: Hashable { let program: SceneProgramKey; let format: UInt; let blend: BlendPreset; let depth: Bool }
    let device: any MTLDevice
    let sampler: any MTLSamplerState
    let depthState: any MTLDepthStencilState
    let clip: any MTLBuffer
    private let vfs: any VirtualFileSystem
    private let transpiler: ShaderTranspiler
    private let preprocessor: ShaderPreprocessor
    private struct FastKey: Hashable { let shader: String; let format: UInt; let blend: BlendPreset; let depth: Bool }
    private var functions: [SceneProgramKey: Functions] = [:], pipelines: [Key: Pipeline] = [:], fastPipelines: [FastKey: Pipeline] = [:]
    private var textureMetaCache: [String: TextureMeta] = [:]
    private let compiler: ShaderCompiler

    init(device: any MTLDevice, vfs: any VirtualFileSystem) throws {
        self.device = device
        self.vfs = vfs
        compiler = ShaderCompiler(device: device, persistLibraries: true)
        transpiler = ShaderTranspiler(vfs: vfs)
        preprocessor = ShaderPreprocessor(vfs: vfs)
        let s = MTLSamplerDescriptor()
        s.minFilter = .linear; s.magFilter = .linear; s.sAddressMode = .clampToEdge; s.tAddressMode = .clampToEdge
        let d = MTLDepthStencilDescriptor(); d.depthCompareFunction = .lessEqual; d.isDepthWriteEnabled = true
        guard let sampler = device.makeSamplerState(descriptor: s), let depth = device.makeDepthStencilState(descriptor: d)
        else {
            throw KabeError.metalUnavailable
        }
        self.sampler = sampler; depthState = depth
        clip = try buffer(sceneQuad(), device)
    }

    func textureDefaults(for shader: String) -> [Int: String] { textureMetadata(for: shader).defaults }

    private func textureMetadata(for shader: String) -> TextureMeta {
        if let cached = textureMetaCache[shader] { return cached }
        guard !shader.hasPrefix("#") else {
            let empty = TextureMeta(combos: [:], defaults: [:])
            textureMetaCache[shader] = empty
            return empty
        }
        var combos: [Int: String] = [:]
        var defaults: [Int: String] = [:]
        for path in ["shaders/\(shader).vert", "shaders/\(shader).frag"] {
            if let text = try? vfs.readString(path) {
                let meta = ShaderPreprocessor.scanTextureMetadata(source: text)
                combos.merge(meta.combos) { _, new in new }
                defaults.merge(meta.defaults) { _, new in new }
            }
        }
        let result = TextureMeta(combos: combos, defaults: defaults)
        textureMetaCache[shader] = result
        return result
    }

    private func resolvedProgramKey(for pass: ScenePass) -> SceneProgramKey {
        let meta = textureMetadata(for: pass.shader)
        guard !meta.combos.isEmpty else { return SceneProgramKey(pass) }
        var effectiveCombos = pass.combos
        for (slot, comboName) in meta.combos {
            guard effectiveCombos[comboName] == nil else { continue }
            let hasTexture: Bool
            if pass.bindings[slot] != nil {
                hasTexture = true
            } else if pass.textures.indices.contains(slot), let name = pass.textures[slot].text, !name.isEmpty {
                hasTexture = true
            } else {
                hasTexture = false
            }
            if hasTexture {
                effectiveCombos[comboName] = 1
            }
        }
        return SceneProgramKey(shader: pass.shader, combos: effectiveCombos)
    }

    private nonisolated static func transpileSource(
        _ key: SceneProgramKey, transpiler: ShaderTranspiler, preprocessor: ShaderPreprocessor
    ) throws -> TranspiledShaderProgram {
        if key.shader == "#puppet" || key.shader == "#lit" {
            let vertex = try preprocessor.preprocess(path: "shaders/generic3d.vert", combos: key.combos)
            if key.shader == "#puppet" {
                return try transpiler.transpile(
                    vertex: vertex, fragment: preprocessor.preprocess(path: "shaders/genericimage2.frag", combos: key.combos))
            }
            let fragment = """
                varying vec2 v_TexCoord; varying vec3 v_Normal; uniform sampler2D g_Texture0;
                uniform vec3 ambient; uniform vec3 sky; uniform vec3 lightColor; uniform vec3 lightDirection;
                void main(){
                    vec3 n=normalize(v_Normal); vec4 c=texSample2D(g_Texture0,v_TexCoord);
                    vec3 dir=lightDirection/max(length(lightDirection),0.00001);
                    vec3 light=ambient+sky*max(0.0,n.z)+lightColor*max(0.0,dot(n,dir));
                    gl_FragColor=vec4(c.rgb*light,c.a);
                }
                """
            return try transpiler.transpile(vertex: vertex, fragment: preprocessor.preprocess(source: fragment))
        }
        if let body = Self.internalFragments[key.shader] {
            return try transpiler.transpile(
                vertexSource: """
                    attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 uv;
                    void main(){gl_Position=vec4(a_Position,1.0);uv=a_TexCoord;}
                    """, fragmentSource: body)
        }
        func resolveShaderPath(_ name: String, ext: String) -> String {
            let direct = "shaders/\(name).\(ext)"
            if let resolved = preprocessor.vfs.resolveWorkshopAsset(direct) { return resolved }
            let lower = name.lowercased()
            if lower.hasPrefix("genericimage") { return "shaders/genericimage4.\(ext)" }
            if lower.hasPrefix("genericparticle") { return "shaders/genericparticle.\(ext)" }
            if lower.hasPrefix("generic3d") { return "shaders/generic3d.\(ext)" }
            return direct
        }
        return try transpiler.transpile(
            vertexPath: resolveShaderPath(key.shader, ext: "vert"),
            fragmentPath: resolveShaderPath(key.shader, ext: "frag"), combos: key.combos)
    }

    private func source(_ key: SceneProgramKey) throws -> TranspiledShaderProgram {
        try Self.transpileSource(key, transpiler: transpiler, preprocessor: preprocessor)
    }
    @MainActor func prepare(_ pass: ScenePass) async throws {
        let key = resolvedProgramKey(for: pass)
        guard functions[key] == nil else { return }
        let meta = textureMetadata(for: pass.shader)
        let transpiled = try await Self.transpileAsync(key, transpiler: transpiler, preprocessor: preprocessor)
        try Task.checkCancellation()
        let p = try await compiler.compile(transpiled)
        functions[key] = Functions(vertex: p.vertexFunction, fragment: p.fragmentFunction, reflection: p.reflection, textureDefaults: meta.defaults, cacheKey: p.cacheKey)
        let id = Key(program: key, format: MTLPixelFormat.rgba16Float.rawValue, blend: .none, depth: false)
        pipelines[id] = try await Pipeline(
            state: compiler.makeRenderPipeline(for: p, colorPixelFormat: .rgba16Float),
            reflection: p.reflection, textureDefaults: meta.defaults)
    }
    private nonisolated static func transpileAsync(
        _ key: SceneProgramKey, transpiler: ShaderTranspiler, preprocessor: ShaderPreprocessor
    ) async throws -> TranspiledShaderProgram {
        try await Task.detached(priority: .userInitiated) {
            try Self.transpileSource(key, transpiler: transpiler, preprocessor: preprocessor)
        }.value
    }
    func pipeline(_ pass: ScenePass, format: MTLPixelFormat, alpha: Bool, depth: Bool, blendPreset: BlendPreset? = nil) throws -> Pipeline {
        let blend = blendPreset ?? (alpha ? .alpha : .none)
        let fastEligible = pass.combos.isEmpty && textureMetadata(for: pass.shader).combos.isEmpty
        if fastEligible {
            let fastKey = FastKey(shader: pass.shader, format: format.rawValue, blend: blend, depth: depth)
            if let cached = fastPipelines[fastKey] { return cached }
        }
        let program = resolvedProgramKey(for: pass), key = Key(program: program, format: format.rawValue, blend: blend, depth: depth)
        if let cached = pipelines[key] {
            if fastEligible {
                fastPipelines[FastKey(shader: pass.shader, format: format.rawValue, blend: blend, depth: depth)] = cached
            }
            return cached
        }
        // A user/script may select a previously unseen COMBO during synchronous drawable encoding.
        if functions[program] == nil {
            let meta = textureMetadata(for: pass.shader)
            let s = try source(program)
            guard let v = try device.makeLibrary(source: s.vertexMSL, options: nil).makeFunction(name: s.vertexFunctionName),
                let f = try device.makeLibrary(source: s.fragmentMSL, options: nil).makeFunction(name: s.fragmentFunctionName)
            else {
                throw KabeError.shaderCompilationFailed(pass.shader)
            }
            let vertexKey = ShaderCompiler.cacheHash([compiler.cacheIdentity, s.vertexMSL])
            let fragmentKey = ShaderCompiler.cacheHash([compiler.cacheIdentity, s.fragmentMSL])
            let programCacheKey = ShaderCompiler.cacheHash([vertexKey, fragmentKey, v.name, f.name])
            functions[program] = Functions(vertex: v, fragment: f, reflection: s.reflection, textureDefaults: meta.defaults, cacheKey: programCacheKey)
        }
        let f = functions[program]!, d = MTLRenderPipelineDescriptor()
        d.vertexFunction = f.vertex; d.fragmentFunction = f.fragment
        if depth { d.depthAttachmentPixelFormat = .depth32Float }
        let c = d.colorAttachments[0]!
        c.pixelFormat = format
        switch blend {
        case .none:
            break
        case .alpha:
            c.isBlendingEnabled = true; c.sourceRGBBlendFactor = .sourceAlpha; c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .additive:
            c.isBlendingEnabled = true; c.sourceRGBBlendFactor = .sourceAlpha; c.sourceAlphaBlendFactor = .zero
            c.destinationRGBBlendFactor = .one; c.destinationAlphaBlendFactor = .one
        }
        let pipelineCacheKey = ShaderCompiler.cacheHash([
            f.cacheKey, "\(format.rawValue)", "\(blend.rawValue)", "\(depth)"
        ])
        let state = try ShaderCompiler.makeArchivedRenderPipeline(
            device: device, descriptor: d, cacheKey: pipelineCacheKey, cacheDirectory: compiler.cacheDirectory)
        let pipeline = Pipeline(state: state, reflection: f.reflection, textureDefaults: f.textureDefaults)
        pipelines[key] = pipeline
        return pipeline
    }

    static let internalFragments = [
        "#blend": """
        varying vec2 uv; uniform sampler2D g_Texture0; uniform sampler2D g_Texture1;
        uniform vec4 modulation; uniform int mode;
        void main(){
            vec4 dst=texSample2D(g_Texture0,uv), src=texSample2D(g_Texture1,uv)*modulation;
            float a=clamp(src.a,0.0,1.0), b=dst.a, opacity=a+b*(1.0-a);
            vec3 s=src.rgb,d=dst.rgb,m=s;
            if(mode==1)m=d+s;
            if(mode==2)m=d*s;
            if(mode==3)m=d+s-d*s;
            if(mode==4)m=mix(2.0*d*s,1.0-2.0*(1.0-d)*(1.0-s),step(vec3(0.5),d));
            if(mode==5)m=min(d,s);
            if(mode==6)m=max(d,s);
            if(mode==7)m=max(vec3(0.0),d-s);
            gl_FragColor=vec4((d*b*(1.0-a)+s*a*(1.0-b)+m*a*b)/max(opacity,0.00001),opacity);
        }
        """,
        "#bloom": """
        varying vec2 uv; uniform sampler2D g_Texture0; uniform sampler2D g_Texture1; uniform vec3 tint; uniform float strength;
        void main(){vec4 c=texSample2D(g_Texture0,uv);gl_FragColor=vec4(c.rgb+texSample2D(g_Texture1,uv).rgb*tint*strength,c.a);}
        """,
        "#straight": """
        varying vec2 uv; uniform sampler2D g_Texture0;
        void main(){vec4 c=texSample2D(g_Texture0,uv);gl_FragColor=vec4(c.rgb/max(c.a,0.00001),c.a);}
        """,
        "#mix": """
        varying vec2 uv; uniform sampler2D g_Texture0; uniform sampler2D g_Texture1; uniform float strength;
        void main(){gl_FragColor=mix(texSample2D(g_Texture0,uv),texSample2D(g_Texture1,uv),strength);}
        """
    ]
}

func sceneQuad(uv: simd_float3x3 = matrix_identity_float3x3) -> [KabeShaderVertex] {
    let corners: [SIMD3<Float>] = [[-1, -1, 0], [1, -1, 0], [1, 1, 0], [-1, 1, 0]]
    return [0, 1, 2, 0, 2, 3].map {
        let p = corners[$0], t = uv * SIMD3((p.x + 1) * 0.5, (1 - p.y) * 0.5, 1)
        return KabeShaderVertex(position: p, texCoord: [t.x, t.y])
    }
}
