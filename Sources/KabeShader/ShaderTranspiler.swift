import Foundation
import KabeCore

public struct ShaderTranspiler: Sendable {
    public let preprocessor: ShaderPreprocessor
    public let cliFallback: ShaderCLIFallback?

    /// Set cliFallback to explicitly select glslang + SPIRV-Cross instead of the native lowering.
    public init(vfs: any VirtualFileSystem = CompositeVFS(mounts: [BuiltinAssetsProvider()]), cliFallback: ShaderCLIFallback? = nil) {
        preprocessor = ShaderPreprocessor(vfs: vfs)
        self.cliFallback = cliFallback
    }

    public func transpile(vertexPath: String, fragmentPath: String, combos: [String: Int] = [:]) throws -> TranspiledShaderProgram {
        try prepare(preprocessor.vfs.readString(vertexPath), vertexPath, preprocessor.vfs.readString(fragmentPath), fragmentPath, combos)
    }

    public func transpile(vertexSource: String, fragmentSource: String, combos: [String: Int] = [:]) throws -> TranspiledShaderProgram {
        try prepare(vertexSource, "shaders/input.vert", fragmentSource, "shaders/input.frag", combos)
    }

    private func prepare(_ v: String, _ vp: String, _ f: String, _ fp: String, _ overrides: [String: Int]) throws -> TranspiledShaderProgram {
        // Metadata often lives in just one stage while both stages test its combo.
        // Conditional includes can in turn introduce another combo declaration.
        var values = overrides
        for _ in 0..<32 {
            let vs = try preprocessor.preprocess(source: v, path: vp, combos: values)
            let fs = try preprocessor.preprocess(source: f, path: fp, combos: values)
            let discovered = try vs.combos.merging(fs.combos) { a, b in
                guard a.defaultValue == b.defaultValue || overrides[a.name] != nil else { throw shaderError("Conflicting defaults for combo \(a.name)") }
                return b
            }
            let next = values.merging(discovered.mapValues(\.value)) { old, _ in old }
            if next == values { return try transpile(vertex: vs, fragment: fs) }
            values = next
        }
        throw shaderError("Combo discovery nesting limit")
    }

    public func transpile(vertex: PreprocessedShader, fragment: PreprocessedShader) throws -> TranspiledShaderProgram {
        let vs = try ShaderStage(vertex, vertex: true), fs = try ShaderStage(fragment, vertex: false)
        let metadata = vertex.materials.merging(fragment.materials) { $0.merging($1) { _, b in b } }
        let combos = try vertex.combos.merging(fragment.combos) { a, b in
            guard a.value == b.value else { throw shaderError("Conflicting defaults for combo \(a.name)") }
            return b
        }
        var fields: [UniformField] = [], end = 0, declarations: [String: ShaderVariable] = [:]
        for v in vs.uniforms + fs.uniforms {
            if let previous = declarations.updateValue(v, forKey: v.name) {
                guard previous == v else { throw shaderError("Conflicting declarations of \(v.name)") }
                continue
            }
            if v.type == "sampler2D" {
                guard Self.slot(v.name) != nil, v.count == nil else { throw shaderError("Invalid texture slot \(v.name)") }
                continue
            }
            guard let type = UniformType(dialect: v.type) else { throw shaderError("Unsupported uniform type \(v.type) for \(v.name)") }
            if let g = ShaderABI.globals[v.name] {
                guard type == g.type, v.count == g.arrayCount else { throw shaderError("Global ABI mismatch: \(v.name)") }
                continue
            }
            if v.name == "g_Bones" {
                guard type == .mat4, v.count == 128 else { throw shaderError("Expected mat4 g_Bones[128]") }
                continue
            }
            if Self.slot(v.name) != nil { throw shaderError("Expected sampler2D \(v.name)") }
            let offset = aligned(end, to: v.count == nil ? type.alignment : 16)
            let size = v.count.map { aligned(type.size, to: 16) * $0 } ?? type.size
            let meta = metadata[v.name] ?? [:]
            fields.append(UniformField(name: v.name, type: type, offset: offset, size: size, arrayCount: v.count,
                                       defaultValue: meta["default"], metadata: meta))
            end = offset + size
        }
        let vsVaryingMap = Dictionary(vs.varyings.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for v in fs.varyings {
            guard let fsType = UniformType(dialect: v.type), !fsType.matrix else {
                throw shaderError("Unsupported varying \(v.name)")
            }
            if let vsVar = vsVaryingMap[v.name] {
                guard let vsType = UniformType(dialect: vsVar.type), !vsType.matrix,
                      vsVar.count == v.count, vsType == fsType else {
                    throw shaderError("Fragment input \(v.name) does not match vertex output")
                }
            }
        }
        let uses = vs.uses.union(fs.uses)
        let ref = ShaderReflection(materialUniforms: fields, materialBufferSize: max(16, aligned(end, to: 16)),
                                   textureSlots: Set(uses.compactMap(Self.slot)).sorted(), combos: combos,
                                   globalUniforms: uses.intersection(ShaderABI.globals.keys),
                                   usesBones: uses.contains("g_Bones") || (combos["SKINNING"]?.value ?? 0) != 0,
                                   requirements: vertex.requirements + fragment.requirements)
        if let cliFallback {
            return try TranspiledShaderProgram(vertexMSL: cliFallback.compile(vs, ref, vs.varyings),
                                               fragmentMSL: cliFallback.compile(fs, ref, vs.varyings),
                                               vertexFunctionName: "kabeVertex", fragmentFunctionName: "kabeFragment", reflection: ref)
        }
        let shared = [Dialect.preamble, ShaderABI.globalMSL, ShaderABI.materialMSL(fields, size: ref.materialBufferSize),
                      try Self.stageIO(vs.varyings)].joined(separator: "\n")
        return try TranspiledShaderProgram(vertexMSL: shared + "\n" + Self.emit(vs, reflection: ref, vertexVaryings: vsVaryingMap),
                                           fragmentMSL: shared + "\n" + Self.emit(fs, reflection: ref, vertexVaryings: vsVaryingMap),
                                           vertexFunctionName: "kabeVertex", fragmentFunctionName: "kabeFragment", reflection: ref)
    }

    private static func slot(_ name: String) -> Int? {
        guard name.hasPrefix("g_Texture"), let n = Int(name.dropFirst(9)), (0..<16).contains(n), name == "g_Texture\(n)" else { return nil }
        return n
    }

    private static func stageIO(_ varyings: [ShaderVariable]) throws -> String {
        var fields = ["float4 kabePosition [[position]];"]
        var loc = 0
        for v in varyings {
            guard let type = UniformType(dialect: v.type), !type.matrix else {
                throw shaderError("Unsupported varying \(v.name)")
            }
            let flat = type.scalar == "float" ? "" : ", flat"
            if let count = v.count {
                guard (1...31).contains(count) else { throw shaderError("Unsupported varying array length \(v.name)[\(count)]") }
                for k in 0..<count {
                    fields.append("\(type.msl) \(Dialect.id(v.name))_\(k) [[user(locn\(loc))\(flat)]];")
                    loc += 1
                }
            } else {
                fields.append("\(type.msl) \(Dialect.id(v.name)) [[user(locn\(loc))\(flat)]];")
                loc += 1
            }
        }
        return "struct KabeStageIO {\n" + fields.joined(separator: "\n") + "\n};"
    }

    static func attribute(_ v: ShaderVariable) throws -> String {
        let key = v.name.lowercased().replacingOccurrences(of: "a_", with: "")
        let field: String, lanes: Int
        switch key {
        case "position": (field, lanes) = ("position", 3)
        case "normal": (field, lanes) = ("normal", 3)
        case "texcoord", "texcoord0", "uv": (field, lanes) = ("texCoord", 2)
        case "color", "color0": (field, lanes) = ("color", 4)
        case "boneindices", "blendindices": (field, lanes) = ("boneIndices", 4)
        case "boneweights", "blendweights": (field, lanes) = ("boneWeights", 4)
        default: throw shaderError("Unknown buffer(0) attribute \(v.name)")
        }
        guard let t = UniformType(dialect: v.type), !t.matrix, v.count == nil else { throw shaderError("Invalid attribute \(v.name)") }
        let x = "kabeVertices[kabeID].\(field)"
        if lanes >= t.lanes { return "\(t.msl)(\(x).\(String("xyzw".prefix(t.lanes))))" }
        let extra = (lanes..<t.lanes).map { $0 == 3 ? "1" : "0" }
        return "\(t.msl)(\(([x] + extra).joined(separator: ", ")))"
    }

    private static func emit(_ stage: ShaderStage, reflection r: ShaderReflection, vertexVaryings: [String: ShaderVariable]) throws -> String {
        let vertex = stage.vertex
        let structs = Set(stage.types.compactMap { $0.dropFirst().first })
        // A nested namespace makes user globals shadow (rather than collide
        // with) names imported by `using namespace metal`, such as rotate.
        var declarations = ["namespace kabeUser {"]
        declarations += try stage.types.map { try Dialect.render($0, structs: structs) }
        declarations += try stage.constants.map { "constant " + (try Dialect.render(Array($0.dropFirst()), structs: structs)) }
        var params = vertex ? ["device const kabeUser::KabeVertex* kabeVertices [[buffer(0)]]", "uint kabeID [[vertex_id]]"]
                            : ["KabeStageIO kabeIn [[stage_in]]"]
        params += ["constant KabeGlobalUniforms& kabeGlobals [[buffer(1)]]", "constant KabeMaterialUniforms& kabeMaterial [[buffer(2)]]"]
        var members: [String] = [], args: [String] = []
        func member(_ declaration: String, _ value: String) { members.append(declaration + ";"); args.append(value) }
        if vertex {
            declarations.append("""
            struct KabeVertex {
                float3 position; float3 normal; float2 texCoord; float4 color; uint4 boneIndices; float4 boneWeights;
            };
            static_assert(sizeof(KabeVertex) == \(MemoryLayout<KabeShaderVertex>.stride), "vertex ABI");
            """)
            for a in stage.attributes { member("\(Dialect.spell(a.type)) \(Dialect.id(a.name))", try attribute(a)) }
            member("float4 gl_Position", "{}")
        } else {
            member("float4 gl_FragCoord", "kabeIn.kabePosition")
            member("float4 \(Dialect.id(stage.colorOutput ?? "gl_FragColor"))", "{}")
        }
        for v in stage.varyings {
            let n = Dialect.id(v.name)
            if vertex {
                if let count = v.count {
                    member("\(Dialect.spell(v.type)) \(n)[\(count)]", "{}")
                } else {
                    member("\(Dialect.spell(v.type)) \(n)", "{}")
                }
            } else if vertexVaryings[v.name] != nil {
                if let count = v.count {
                    let elems = (0..<count).map { "kabeIn.\(n)_\($0)" }.joined(separator: ", ")
                    member("\(Dialect.spell(v.type)) \(n)[\(count)]", "{\(elems)}")
                } else {
                    member("\(Dialect.spell(v.type)) \(n)", "kabeIn.\(n)")
                }
            } else {
                // Fragment varying absent from vertex outputs (e.g., dead varying in official WPE shaders):
                // zero-initialize rather than referencing a non-existent KabeStageIO field.
                if let count = v.count {
                    member("\(Dialect.spell(v.type)) \(n)[\(count)]", "{}")
                } else {
                    member("\(Dialect.spell(v.type)) \(n)", "{}")
                }
            }
        }
        for g in ShaderABI.globalFields where stage.uses.contains(g.name) {
            member((g.arrayCount == nil ? g.type.msl : "constant \(g.type.msl)*") + " " + g.name, "kabeGlobals." + g.name)
        }
        for (i, f) in r.materialUniforms.enumerated() where stage.uses.contains(f.name) {
            let value = "kabeMaterial.kabeField\(i)"
            member((f.arrayCount == nil ? f.type.msl : "constant KabeArray\(i)&") + " " + Dialect.id(f.name),
                   f.arrayCount == nil ? f.type.load(value) : value)
        }
        if (vertex && r.usesBones) || stage.uses.contains("g_Bones") {
            params.append("constant float4x4* g_Bones [[buffer(3)]]"); member("constant float4x4* g_Bones", "g_Bones")
        }
        for n in r.textureSlots where stage.uses.contains("g_Texture\(n)") {
            let t = "g_Texture\(n)"
            params += ["texture2d<float> \(t) [[texture(\(n))]]", "sampler \(t)_sampler [[sampler(\(n))]]"]
            member("KabeSampler2D \(t)", "{\(t), \(t)_sampler}")
        }
        members += try stage.privateVars.map { try Dialect.render($0, structs: structs) }
        var stageWidths: [String: Int] = [:]
        for v in stage.uniforms + stage.attributes + stage.varyings {
            if let ut = UniformType(dialect: v.type), ut.lanes > 1, !ut.matrix { stageWidths[v.name] = ut.lanes }
        }
        members += try stage.functions.map { try Dialect.function($0, structs: structs, varWidths: stageWidths) }
        declarations.append("struct KabeInvocation {\n" + members.joined(separator: "\n") + "\n};\n}")
        let result = vertex ? "vertex KabeStageIO kabeVertex" : "fragment float4 kabeFragment"
        declarations.append("\(result)(\(params.joined(separator: ",\n"))) {\nkabeUser::KabeInvocation env {\(args.joined(separator: ", "))};\nenv.we_main();")
        if vertex {
            declarations.append("KabeStageIO out {}; out.kabePosition = env.gl_Position;")
            for v in stage.varyings {
                let n = Dialect.id(v.name)
                if let count = v.count {
                    for k in 0..<count { declarations.append("out.\(n)_\(k) = env.\(n)[\(k)];") }
                } else {
                    declarations.append("out.\(n) = env.\(n);")
                }
            }
            declarations.append("return out;")
        } else { declarations.append("return env.\(Dialect.id(stage.colorOutput ?? "gl_FragColor"));") }
        return declarations.joined(separator: "\n") + "\n}"
    }
}
