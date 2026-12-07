import Foundation

public struct ShaderCLIFallback: Sendable {
    public let glslangValidator: URL
    public let spirvCross: URL

    public init(glslangValidator: URL, spirvCross: URL) {
        self.glslangValidator = glslangValidator
        self.spirvCross = spirvCross
    }

    public static func discover() -> Self? {
        let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") } +
            ["/opt/homebrew/bin", "/usr/local/bin"]
        func find(_ name: String) -> URL? {
            dirs.map { URL(fileURLWithPath: String($0)).appendingPathComponent(name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        guard let g = find("glslangValidator"), let s = find("spirv-cross") else { return nil }
        return Self(glslangValidator: g, spirvCross: s)
    }

    func compile(_ stage: ShaderStage, _ r: ShaderReflection, _ varyingOrder: [ShaderVariable]) throws -> String {
        let vert = stage.vertex, suffix = vert ? "vert" : "frag"
        var source = ["#version 450"]
        var map = ["main": "we_main", "mul": "kabeMul", "frac": "fract", "lerp": "mix", "atan2": "atan",
                   "ddx": "dFdx", "ddy": "dFdy", "texSample2D": "texture", "texture2D": "texture", "texSample2DBias": "texture",
                   "texSample2DLod": "kabeLod", "saturate": "kabeSaturate", "M_PI": "3.14159265359",
                   "M_PI_HALF": "1.57079632679", "M_PI_2": "6.28318530718", "SQRT_2": "1.41421356237", "SQRT_3": "1.73205080756"]
        for type in UniformType.allCases { map[type.msl] = type.rawValue }
        for n in 2...4 { map["CAST\(n)"] = "vec\(n)"; map["CAST\(n)X\(n)"] = "mat\(n)" }
        source += ["#define kabeMul(a,b) ((b)*(a))", "#define kabeSaturate(x) clamp((x),0.,1.)",
                   "vec4 kabeLod(sampler2D s, vec4 uv) {return textureLod(s, uv.xy, uv.w);}",
                   "vec4 kabeLod(sampler2D s, vec2 uv, float lod) {return textureLod(s, uv, lod);}"]
        if !vert {
            map["texSample2DBias"] = "kabeBias"
            source += ["vec4 kabeBias(sampler2D s, vec4 p) { return texture(s,p.xy,p.w); }",
                       "vec4 kabeBias(sampler2D s, vec2 uv, float bias) { return texture(s,uv,bias); }"]
        }
        func block(_ name: String, _ binding: Int, _ fields: [UniformField], std140: Bool) -> String {
            let members = fields.map { f in
                "layout(offset=\(f.offset)) \(f.type.rawValue) \(Dialect.id(f.name))\(f.arrayCount.map { "[\($0)]" } ?? "");"
            }
            return "layout(\(std140 ? "std140" : "std430"),binding=\(binding)) \(std140 ? "uniform" : "readonly buffer") \(name) {\n" +
                members.joined(separator: "\n") + "\n};"
        }
        source.append(block("KabeGlobalUniforms", 1, ShaderABI.globalFields, std140: false))
        if !r.materialUniforms.isEmpty { source.append(block("KabeMaterialUniforms", 2, r.materialUniforms, std140: true)) }
        if r.usesBones { source.append("layout(std140,binding=3) uniform KabeBones { mat4 g_Bones[128]; };") }
        for i in r.textureSlots { source.append("layout(set=1,binding=\(i)) uniform sampler2D g_Texture\(i);") }
        for (i, v) in varyingOrder.enumerated() where stage.varyings.contains(v) {
            guard let type = UniformType(dialect: v.type), !type.matrix, v.count == nil else { throw shaderError("Unsupported varying \(v.name)") }
            let flat = type.scalar == "float" ? "" : "flat "
            source.append("layout(location=\(i)) \(flat)\(vert ? "out" : "in") \(type.rawValue) \(Dialect.id(v.name));")
        }
        var setup: [String] = []
        if vert {
            source.append("""
            struct KabeVertex { vec3 position; float pad0; vec3 normal; float pad1; vec2 texCoord; vec2 pad2; vec4 color; uvec4 boneIndices; vec4 boneWeights; };
            layout(std430,binding=0) readonly buffer KabeVertexBuffer { KabeVertex kabeVertices[]; };
            """)
            for v in stage.attributes {
                let expr = try ShaderTranspiler.attribute(v)
                guard let type = UniformType(dialect: v.type) else { throw shaderError("Invalid attribute \(v.name)") }
                source.append("\(type.rawValue) \(Dialect.id(v.name));")
                let glsl = ShaderTokens.scan(expr).map { $0 == "kabeID" ? "gl_VertexIndex" : map[$0] ?? $0 }.joined(separator: " ")
                setup.append("\(Dialect.id(v.name)) = \(glsl);")
            }
        } else {
            let color = Dialect.id(stage.colorOutput ?? "kabeOutput")
            map["gl_FragColor"] = color
            source.append("layout(location=0) out vec4 \(color);")
        }
        let prototypes = stage.functions.map { Array($0.prefix(while: { $0 != "{" })) + [";"] }
        let declarations = stage.types + stage.constants.map { ["const"] + $0.dropFirst() } + stage.privateVars + prototypes + stage.functions
        for d in declarations { source.append(d.map { map[$0] ?? Dialect.id($0) }.joined(separator: " ")) }
        source.append("void main() { \(setup.joined(separator: "\n")) we_main(); }")

        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let input = dir.appendingPathComponent("shader.\(suffix)"), spv = dir.appendingPathComponent("stage.spv")
        let output = dir.appendingPathComponent("result.metal")
        try source.joined(separator: "\n").write(to: input, atomically: false, encoding: .utf8)
        try runShaderTool(glslangValidator, ["-V", "-o", spv.path, input.path])
        try runShaderTool(spirvCross, [spv.path, "--msl", "--msl-version", "20400", "--msl-decoration-binding",
                                       "--rename-entry-point", "main", vert ? "kabeVertex" : "kabeFragment", suffix, "--output", output.path])
        return try String(contentsOf: output, encoding: .utf8)
    }
}

func runShaderTool(_ url: URL, _ arguments: [String]) throws {
    let process = Process(), pipe = Pipe()
    process.executableURL = url; process.arguments = arguments
    process.standardError = pipe; process.standardOutput = pipe
    try process.run()
    let log = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw shaderError("\(url.lastPathComponent): \(String(decoding: log.prefix(16384), as: UTF8.self))")
    }
}
