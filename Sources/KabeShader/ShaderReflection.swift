import Foundation

public enum UniformType: String, CaseIterable, Sendable {
    case float, vec2, vec3, vec4, int, ivec2, ivec3, ivec4, uint, uvec2, uvec3, uvec4
    case bool, bvec2, bvec3, bvec4, mat2, mat3, mat4

    var lanes: Int { rawValue.last?.wholeNumberValue ?? 1 }
    var matrix: Bool { rawValue.hasPrefix("mat") }
    var scalar: String {
        switch self {
        case .int, .ivec2, .ivec3, .ivec4: "int"
        case .uint, .uvec2, .uvec3, .uvec4: "uint"
        case .bool, .bvec2, .bvec3, .bvec4: "bool"
        default: "float"
        }
    }
    var msl: String { matrix ? "float\(lanes)x\(lanes)" : scalar + (lanes == 1 ? "" : "\(lanes)") }
    var storage: String {
        if self == .mat2 { return "KabeMat2" }
        if matrix { return msl }
        return (lanes == 3 ? "packed_" : "") + msl.replacingOccurrences(of: "bool", with: "int")
    }
    var alignment: Int { matrix || lanes >= 3 ? 16 : lanes * 4 }
    var size: Int { matrix ? lanes * 16 : lanes * 4 }

    init?(dialect: String) {
        guard let t = Self.allCases.first(where: { $0.rawValue == dialect || $0.msl == dialect }) else { return nil }
        self = t
    }

    func load(_ value: String) -> String {
        if self == .mat2 { return "float2x2(\(value).c0.xy, \(value).c1.xy)" }
        return storage == msl ? value : "\(msl)(\(value))"
    }
}

public struct UniformField: Sendable, Equatable {
    public let name: String
    public let type: UniformType
    public let offset: Int
    public let size: Int
    public let arrayCount: Int?
    public let defaultValue: ShaderValue?
    public let metadata: [String: ShaderValue]
}

public struct ShaderReflection: Sendable {
    public let materialUniforms: [UniformField]
    public let materialBufferSize: Int
    public let textureSlots: [Int]
    public let combos: [String: ShaderCombo]
    public let globalUniforms: Set<String>
    public let usesBones: Bool
    public let requirements: [[String: ShaderValue]]
}

public struct TranspiledShaderProgram: Sendable {
    public let vertexMSL: String
    public let fragmentMSL: String
    public let vertexFunctionName: String
    public let fragmentFunctionName: String
    public let reflection: ShaderReflection
}

/// Canonical buffer(0) element. SIMD3's stride is 16 on both sides of the ABI.
@frozen public struct KabeShaderVertex: Sendable {
    public var position: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var texCoord: SIMD2<Float>
    public var color: SIMD4<Float>
    public var boneIndices: SIMD4<UInt32>
    public var boneWeights: SIMD4<Float>

    public init(position: SIMD3<Float>, normal: SIMD3<Float> = [0, 0, 1], texCoord: SIMD2<Float> = .zero,
                color: SIMD4<Float> = .one, boneIndices: SIMD4<UInt32> = .zero, boneWeights: SIMD4<Float> = .zero) {
        self.position = position; self.normal = normal; self.texCoord = texCoord
        self.color = color; self.boneIndices = boneIndices; self.boneWeights = boneWeights
    }
}

func aligned(_ value: Int, to alignment: Int) -> Int { (value + alignment - 1) & ~(alignment - 1) }

public enum ShaderABI: Sendable {
    /// Globals use native Metal layout, not material std140 array strides.
    public static let globalFields: [UniformField] = {
        var result: [UniformField] = [], offset = 0
        func add(_ name: String, _ type: UniformType, _ count: Int? = nil) {
            offset = aligned(offset, to: type.alignment)
            let size = (type.lanes == 3 && !type.matrix ? 16 : type.size) * (count ?? 1)
            result.append(UniformField(name: name, type: type, offset: offset, size: size,
                                       arrayCount: count, defaultValue: nil, metadata: [:]))
            offset += size
        }
        for n in ["ModelMatrix", "ModelMatrixInverse", "ViewMatrix", "ProjectionMatrix", "ViewProjectionMatrix",
                  "ModelViewProjectionMatrix", "ModelViewProjectionMatrixInverse",
                  "EffectModelMatrix", "EffectModelViewProjectionMatrix", "EffectModelViewProjectionMatrixInverse",
                  "EffectTextureProjectionMatrix", "EffectTextureProjectionMatrixInverse", "LayerModelMatrix"] {
            add("g_" + n, .mat4)
        }
        add("g_NormalModelMatrix", .mat3)
        for n in ["Time", "Daytime", "Frametime", "FrameTime"] { add("g_" + n, .float) }
        add("g_Screen", .vec3); add("g_TexelSize", .vec2); add("g_TexelSizeHalf", .vec2)
        add("g_PointerPosition", .vec2); add("g_PointerPositionLast", .vec2); add("g_ParallaxPosition", .vec2)
        add("g_PointerState", .vec4)
        for i in 0..<10 {
            add("g_Texture\(i)Resolution", .vec4)
            add("g_Texture\(i)Rotation", .vec4)
            add("g_Texture\(i)Translation", .vec2)
            add("g_Texture\(i)Texel", .vec4)
            add("g_Texture\(i)MipMapInfo", .float)
        }
        for n in [16, 32, 64] {
            for side in ["Left", "Right"] { add("g_AudioSpectrum\(n)\(side)", .float, n) }
        }
        return result
    }()

    public static let globalBufferSize = aligned(globalFields.last.map { $0.offset + $0.size } ?? 0, to: 16)
    static let globals = Dictionary(uniqueKeysWithValues: globalFields.map { ($0.name, $0) })
    static let globalMSL: String = {
        let members = globalFields.map { "\($0.type.msl) \($0.name)\($0.arrayCount.map { "[\($0)]" } ?? "");" }
        return "struct KabeGlobalUniforms {\n" + members.joined(separator: "\n") +
            "\n};\nstatic_assert(sizeof(KabeGlobalUniforms) == \(globalBufferSize), \"globals ABI\");"
    }()

    static func materialMSL(_ fields: [UniformField], size: Int) -> String {
        var prefix = ["struct KabeMat2 { float4 c0, c1; };"], members: [String] = [], end = 0
        for (i, f) in fields.enumerated() {
            let type = f.type, name = "kabeField\(i)"
            if end < f.offset { members.append("uchar kabePad\(i)[\(f.offset - end)];") }
            if let count = f.arrayCount {
                prefix.append("""
                struct alignas(16) KabeSlot\(i) { \(type.storage) x; };
                struct KabeArray\(i) {
                    KabeSlot\(i) data[\(count)];
                    \(type.msl) operator[](uint i) const constant { return \(type.load("data[i].x")); }
                };
                """)
                members.append("KabeArray\(i) \(name);")
            } else { members.append("alignas(\(type.alignment)) \(type.storage) \(name);") }
            end = f.offset + f.size
        }
        if members.isEmpty { members.append("float unused;") }
        return (prefix + ["struct alignas(16) KabeMaterialUniforms {", members.joined(separator: "\n"), "};",
                          "static_assert(sizeof(KabeMaterialUniforms) == \(size), \"material ABI\");"]).joined(separator: "\n")
    }
}
