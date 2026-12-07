import Foundation
import KabeCore
import KabeShader
import Metal
import simd

struct SceneFrameUniforms {
    var time: Float = 0, dt: Float = 0, daytime: Float = 0
    var screen = SIMD2<Float>.one, pointer = SIMD2<Float>(repeating: 0.5), last = SIMD2<Float>(repeating: 0.5)
    var audio = AudioSpectrumSnapshot.silent
    var model = matrix_identity_float4x4, view = matrix_identity_float4x4, projection = matrix_identity_float4x4

    func bytes(_ textures: [Int: SceneTexture]) -> Data {
        let mvp = projection * view * model
        var data = Data(count: ShaderABI.globalBufferSize)
        data.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            for f in ShaderABI.globalFields {
                let p = dst.baseAddress!.advanced(by: f.offset)
                func put<T>(_ value: T) {
                    withUnsafeBytes(of: value) { p.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
                }
                switch f.name {
                case "g_ModelMatrix": put(model)
                case "g_ViewMatrix": put(view)
                case "g_ProjectionMatrix": put(projection)
                case "g_ModelViewProjectionMatrix", "g_EffectTextureProjectionMatrix": put(mvp)
                case "g_ModelViewProjectionMatrixInverse", "g_EffectTextureProjectionMatrixInverse": put(mvp.inverse)
                case "g_Time": put(time)
                case "g_FrameTime": put(dt)
                case "g_Daytime": put(daytime)
                case "g_Screen": put(SIMD3(screen, 1 / screen.x))
                case "g_PointerPosition": put(pointer)
                case "g_PointerPositionLast": put(last)
                default:
                    if f.name.hasPrefix("g_Texture"), let i = f.name.dropFirst(9).first?.wholeNumberValue {
                        let t = textures[i], uv = t?.uv ?? matrix_identity_float3x3
                        if f.name.hasSuffix("Resolution") {
                            put(t?.resolution ?? .one)
                        } else if f.name.hasSuffix("Rotation") {
                            put(SIMD4(uv[0].x, uv[1].x, uv[0].y, uv[1].y))
                        } else {
                            put(SIMD2(uv[2].x, uv[2].y))
                        }
                    } else if let count = f.arrayCount {
                        let left = f.name.hasSuffix("Left"), samples: [Float]
                        switch count {
                        case 16: samples = left ? audio.left16 : audio.right16
                        case 32: samples = left ? audio.left32 : audio.right32
                        default: samples = left ? audio.left64 : audio.right64
                        }
                        samples.withUnsafeBytes {
                            if let base = $0.baseAddress { p.copyMemory(from: base, byteCount: min($0.count, f.size)) }
                        }
                    }
                }
            }
        }
        return data
    }
}

func materialBytes(_ reflection: ShaderReflection, _ constants: SceneFields) -> Data {
    var data = Data(count: reflection.materialBufferSize)
    data.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
        for f in reflection.materialUniforms {
            let alias = f.metadata["material"]?.text ?? f.name
            guard let raw = constants[f.name] ?? constants[alias] ?? f.defaultValue else { continue }
            let n = raw.numbers, type = f.type.rawValue
            let lanes = type.last?.wholeNumberValue ?? 1, matrix = type.hasPrefix("mat")
            let columns = matrix ? lanes : 1, count = f.arrayCount ?? 1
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
    return data
}

struct SceneProgramKey: Hashable {
    let shader: String
    let combos: [String: Int]
    init(_ p: ScenePass) { shader = p.shader; combos = p.combos }
}

final class SceneGPU {
    struct Pipeline {
        let state: any MTLRenderPipelineState
        let reflection: ShaderReflection
    }
    private struct Functions {
        let vertex, fragment: any MTLFunction
        let reflection: ShaderReflection
    }
    private struct Key: Hashable { let program: SceneProgramKey; let format: UInt; let alpha, depth: Bool }
    let device: any MTLDevice
    let sampler: any MTLSamplerState
    let depthState: any MTLDepthStencilState
    let clip: any MTLBuffer
    private let transpiler: ShaderTranspiler
    private let preprocessor: ShaderPreprocessor
    private var functions: [SceneProgramKey: Functions] = [:], pipelines: [Key: Pipeline] = [:]
    private let compiler: ShaderCompiler

    init(device: any MTLDevice, vfs: any VirtualFileSystem) throws {
        self.device = device
        compiler = ShaderCompiler(device: device, persistLibraries: false)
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

    private func source(_ key: SceneProgramKey) throws -> TranspiledShaderProgram {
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
        return try transpiler.transpile(
            vertexPath: "shaders/\(key.shader).vert",
            fragmentPath: "shaders/\(key.shader).frag", combos: key.combos)
    }
    @MainActor func prepare(_ pass: ScenePass) async throws {
        let key = SceneProgramKey(pass)
        guard functions[key] == nil else { return }
        let p = try await compiler.compile(source(key))
        functions[key] = Functions(vertex: p.vertexFunction, fragment: p.fragmentFunction, reflection: p.reflection)
        let id = Key(program: key, format: MTLPixelFormat.rgba16Float.rawValue, alpha: false, depth: false)
        pipelines[id] = try await Pipeline(
            state: compiler.makeRenderPipeline(for: p, colorPixelFormat: .rgba16Float),
            reflection: p.reflection)
    }
    func pipeline(_ pass: ScenePass, format: MTLPixelFormat, alpha: Bool, depth: Bool) throws -> Pipeline {
        let program = SceneProgramKey(pass), key = Key(program: program, format: format.rawValue, alpha: alpha, depth: depth)
        if let cached = pipelines[key] { return cached }
        // A user/script may select a previously unseen COMBO during synchronous drawable encoding.
        if functions[program] == nil {
            let s = try source(program)
            guard let v = try device.makeLibrary(source: s.vertexMSL, options: nil).makeFunction(name: s.vertexFunctionName),
                let f = try device.makeLibrary(source: s.fragmentMSL, options: nil).makeFunction(name: s.fragmentFunctionName)
            else {
                throw KabeError.shaderCompilationFailed(pass.shader)
            }
            functions[program] = Functions(vertex: v, fragment: f, reflection: s.reflection)
        }
        let f = functions[program]!, d = MTLRenderPipelineDescriptor()
        d.vertexFunction = f.vertex; d.fragmentFunction = f.fragment
        if depth { d.depthAttachmentPixelFormat = .depth32Float }
        let c = d.colorAttachments[0]!
        c.pixelFormat = format
        if alpha {
            c.isBlendingEnabled = true; c.sourceRGBBlendFactor = .sourceAlpha; c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        let pipeline = try Pipeline(state: device.makeRenderPipelineState(descriptor: d), reflection: f.reflection)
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
