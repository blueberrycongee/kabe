import Foundation
import KabeCore
import KabeShader
import Metal
import Testing

struct ShaderMetalTests {
    static let vertex = """
    in vec3 a_Position; in vec2 a_TexCoord; out vec2 v_UV;
    void main() { gl_Position=CAST4(a_Position,1.0); v_UV=a_TexCoord; }
    """

    @Test func builtinManifestChainAndRealMetalPipelines() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let provider = BuiltinAssetsProvider(), vfs = CompositeVFS(mounts: [provider])
        let t = ShaderTranspiler(vfs: vfs), compiler = ShaderCompiler(device: device, cacheDirectory: nil)
        let names = BuiltinAssetsProvider.effectNames
        let expected = """
        waterwaves waterripple shake foliage blur motionblur bloom godrays scroll tint opacity pulse blend transform
        perspective vortex refraction fire filmgrain chromaticaberration lightshafts colorize reflection iris
        localcontrast skew fisheye swing twirl spin clouds depthparallax cursorripple xray edgeglow nitro pulse_audio
        """
        #expect(names == expected.split(whereSeparator: \.isWhitespace).map(String.init).sorted())
        #expect(provider.listFiles(prefix: "effects/").count == names.count)
        var paths = BuiltinAssetsProvider.baseShaders
        for effect in names {
            let data = try vfs.readData("effects/\(effect)/effect.json")
            let e = try JSONDecoder().decode(Effect.self, from: data)
            #expect(e.dependencies.allSatisfy(vfs.exists))
            let material = try JSONDecoder().decode(Material.self, from: vfs.readData(try #require(e.passes.first).material))
            let shader = try #require(material.passes.first?.shader)
            #expect(shader == "effects/\(effect)")
            paths.append(shader)
        }
        for path in paths {
            let source = try t.transpile(vertexPath: "shaders/\(path).vert", fragmentPath: "shaders/\(path).frag")
            do {
                let p = try await compiler.compile(source)
                _ = try await compiler.makeRenderPipeline(for: p)
            } catch { Issue.record("\(path): \(error.localizedDescription)") }
        }
        let skin = try t.transpile(vertexPath: "shaders/generic3d.vert", fragmentPath: "shaders/generic3d.frag", combos: ["SKINNING": 1])
        #expect(skin.reflection.usesBones)
        #expect(skin.vertexMSL.contains("[[buffer(3)]]"))
        let p = try await compiler.compile(skin)
        _ = try await compiler.makeRenderPipeline(for: p)
    }

    @Test func dialectHelpersReservedNamesAndReflection() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let t = ShaderTranspiler()
        let source = try t.transpile(vertexSource: Self.vertex, fragmentSource: """
        in vec2 v_UV; out vec4 result;
        uniform sampler2D g_Texture15;
        uniform float amount; // {"material":"amount","default":0.25}
        uniform vec3 tint;
        uniform float point;
        uniform mat3 basis;
        uniform vec2 weights[3];
        struct Item { vec2 sample; float thread; };
        const float half = M_PI_2;
        const mat2 rotate = mat2(vec4(0,1,-1,0));
        const vec2 seed = CAST2(vec4(3,2,1,0));
        void fill(out float taps[2]) { taps[0]=seed.x; taps[1]=seed.y; }
        void adjust(in vec2 uv, out vec2 sample, inout float thread) {
            const float constant=0.5;
            mat2 small=mul(rotate,CAST2X2(constant));
            sample=mul(small,CAST2(uv));
            thread=atan2(sample.x,sample.y)+frac(half);
        }
        vec4 fetch(in sampler2D texture, vec2 uv) {
            return texSample2DLod(texture,uv,0.0)+texSample2DBias(texture,uv,0.1);
        }
        void main() {
            vec2 sample; float device=point;
            float taps[2]; fill(taps);
            adjust(v_UV,sample,device);
            Item kernel=Item(sample,device);
            mat3 sampler=CAST3X3(CAST4X4(1.0));
            vec3 union=mul(basis,mul(sampler,CAST3(kernel.sample,1.0)));
            ivec3 idx=ivec3(1); bvec3 flags=bvec3(true);
            if (!flags.x) discard;
            result=lerp(fetch(g_Texture15,sample+weights[idx.x]),texSample2D(g_Texture15,v_UV),saturate(amount));
            result.rgb+=union*tint+ddx(device)+ddy(gl_FragCoord.y)+M_PI+vec3(sample,vec2(taps[0],taps[1]));
        }
        """)
        let f = source.reflection.materialUniforms
        #expect(f.map(\.name) == ["amount", "tint", "point", "basis", "weights"])
        #expect(f.map(\.offset) == [0, 16, 28, 32, 80])
        #expect(f.map(\.size) == [4, 12, 4, 48, 48])
        #expect(f[0].defaultValue == .number(0.25))
        #expect(source.reflection.materialBufferSize == 128)
        #expect(source.reflection.textureSlots == [15])
        #expect(source.fragmentMSL.contains("thread float2 & we_sample"))
        #expect(source.fragmentMSL.contains("[[sampler(15)]]"))
        let compiler = ShaderCompiler(device: device, cacheDirectory: nil)
        let p = try await compiler.compile(source)
        _ = try await compiler.makeRenderPipeline(for: p)
    }

    @Test func incompatibleInterfaceRejected() {
        let t = ShaderTranspiler()
        for fs in ["in vec3 v_UV;", "uniform sampler2D g_Texture16;", "uniform vec4 g_Time;", "uniform mat4 g_Bones[2];"] {
            #expect(throws: (any Error).self) {
                try t.transpile(vertexSource: Self.vertex, fragmentSource: fs + "void main(){gl_FragColor=vec4(1);}")
            }
        }
    }

    @Test func comboDeclaredInFragmentAlsoSelectsVertexBranch() throws {
        let vertex = """
        attribute vec3 a_Position;
        void main() {
        #if PROJECT
        gl_Position = mul(g_ModelViewProjectionMatrix, vec4(a_Position,1));
        #else
        gl_Position = vec4(a_Position,1);
        #endif
        }
        """
        let fragment = """
        // [COMBO] {"combo":"PROJECT","default":1}
        void main(){gl_FragColor=vec4(1);}
        """
        let t = ShaderTranspiler()
        #expect(try t.transpile(vertexSource: vertex, fragmentSource: fragment).reflection.globalUniforms == ["g_ModelViewProjectionMatrix"])
        #expect(try t.transpile(vertexSource: vertex, fragmentSource: fragment, combos: ["PROJECT": 0]).reflection.globalUniforms.isEmpty)
    }

    @Test func memoryDiskAndBinaryArchiveCache() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), vfs = ShaderTranspiler()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = ShaderCompiler(device: device, cacheDirectory: dir, persistLibraries: true)
        let p = try vfs.transpile(vertexPath: "shaders/passthrough.vert", fragmentPath: "shaders/passthrough.frag")
        let cold = try await first.compile(p)
        _ = try await first.compile(p)
        _ = try await first.makeRenderPipeline(for: cold)
        let a = await first.statistics
        #expect(a.sourceCompilations == 2 && a.memoryHits == 2 && a.archiveWrites == 1)
        let second = ShaderCompiler(device: device, cacheDirectory: dir)
        let warm = try await second.compile(p)
        #expect(warm.cacheKey.count == 64 && warm.cacheKey == cold.cacheKey)
        _ = try await second.makeRenderPipeline(for: warm)
        let b = await second.statistics
        // Virtualized GPUs can accept MTLBinaryArchive writes yet never satisfy
        // failOnBinaryArchiveMiss lookups; only assert round-trips when the
        // device actually supports them.
        let archivesWork = try Self.binaryArchivesWork(device: device, program: warm)
        if archivesWork {
            #expect(b.archiveHits == 1 && b.archiveWrites == 0)
        }
        // Offline .metallib creation is optional on Macs without the Metal toolchain.
        if ShaderCompiler.supportsDiskLibraries {
            #expect(b.diskLibraryHits == 2 && b.sourceCompilations == 0)
        }
        _ = try await second.makeRenderPipeline(for: warm, colorPixelFormat: .rgba16Float)
        if archivesWork {
            #expect(await second.statistics.archiveWrites == 1)
        }
    }

    private static func binaryArchivesWork(device: any MTLDevice, program: CompiledShaderProgram) throws -> Bool {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = program.vertexFunction
        desc.fragmentFunction = program.fragmentFunction
        desc.colorAttachments[0]?.pixelFormat = .bgra8Unorm
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("probe.archive")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let archive = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor()),
              (try? archive.addRenderPipelineFunctions(descriptor: desc)) != nil else { return false }
        try archive.serialize(to: url)
        let existing = MTLBinaryArchiveDescriptor()
        existing.url = url
        guard let reopened = try? device.makeBinaryArchive(descriptor: existing) else { return false }
        desc.binaryArchives = [reopened]
        return (try? device.makeRenderPipelineState(descriptor: desc, options: .failOnBinaryArchiveMiss, reflection: nil)) != nil
    }

    @Test func optionalCLIFallbackLinksOnMetal() async throws {
        guard let tools = ShaderCLIFallback.discover() else { return }
        let compiler = ShaderCompiler(device: try #require(MTLCreateSystemDefaultDevice()), cacheDirectory: nil)
        let t = ShaderTranspiler(cliFallback: tools)
        let p = try t.transpile(vertexSource: Self.vertex, fragmentSource: """
        varying vec2 v_UV; uniform sampler2D g_Texture9; uniform float amount;
        void main(){gl_FragColor=texSample2D(g_Texture9,v_UV)*(amount+g_Time);}
        """)
        #expect(p.fragmentMSL.contains("[[texture(9)]]"))
        #expect(p.fragmentMSL.contains("[[sampler(9)]]"))
        let f = try await compiler.compile(p)
        _ = try await compiler.makeRenderPipeline(for: f)
    }

    @Test func unmatchedFragmentVaryingZeroInitializesAndLinksOnMetal() async throws {
        let compiler = ShaderCompiler(device: try #require(MTLCreateSystemDefaultDevice()), cacheDirectory: nil)
        let t = ShaderTranspiler()
        let v = """
        attribute vec3 a_Position;
        attribute vec2 a_TexCoord;
        uniform mat4 g_ModelViewProjectionMatrix;
        varying vec2 v_UV;
        void main() {
            gl_Position = mul(vec4(a_Position, 1.0), g_ModelViewProjectionMatrix);
            v_UV = a_TexCoord;
        }
        """
        let f = """
        uniform sampler2D g_Texture0;
        varying vec2 v_UV;
        varying vec4 v_Scroll;
        void main() {
            gl_FragColor = texSample2D(g_Texture0, v_UV + v_Scroll.xy);
        }
        """
        let program = try t.transpile(vertexSource: v, fragmentSource: f)
        #expect(program.fragmentMSL.contains("v_Scroll;"))
        let compiled = try await compiler.compile(program)
        _ = try await compiler.makeRenderPipeline(for: compiled)
    }

    @Test func builtinCommonCompositeAndRefractParticleCompileOnMetal() async throws {
        let compiler = ShaderCompiler(device: try #require(MTLCreateSystemDefaultDevice()), cacheDirectory: nil)
        let provider = BuiltinAssetsProvider()
        let vfs = CompositeVFS(mounts: [provider])
        let t = ShaderTranspiler(vfs: vfs)
        let compositeFrag = """
        #include "common_composite.h"
        uniform sampler2D g_Texture0;
        uniform sampler2D g_Texture1;
        varying vec2 v_TexCoord;
        void main() {
            vec4 base = texSample2D(g_Texture0, v_TexCoord);
            vec4 overlay = texSample2D(g_Texture1, v_TexCoord);
            gl_FragColor = ApplyComposite(base, overlay);
        }
        """
        let vert = try String(decoding: vfs.readData("shaders/passthrough.vert"), as: UTF8.self)
        for mode in 0...3 {
            let p = try t.transpile(
                vertexSource: vert,
                fragmentSource: compositeFrag,
                combos: ["COMPOSITE": mode, "COMPOSITEMONO": mode == 3 ? 1 : 0]
            )
            let compiled = try await compiler.compile(p)
            _ = try await compiler.makeRenderPipeline(for: compiled)
        }
        let refractProgram = try t.transpile(
            vertexPath: "shaders/genericparticle.vert",
            fragmentPath: "shaders/genericparticle.frag",
            combos: ["REFRACT": 1]
        )
        let compiledRefract = try await compiler.compile(refractProgram)
        _ = try await compiler.makeRenderPipeline(for: compiledRefract)
    }

    @Test func hlslDialectHelpersAndExtraCommonHeadersCompileOnMetal() async throws {
        let compiler = ShaderCompiler(device: try #require(MTLCreateSystemDefaultDevice()), cacheDirectory: nil)
        let vfs = CompositeVFS(mounts: [BuiltinAssetsProvider()])
        let t = ShaderTranspiler(vfs: vfs)
        let vert = try String(decoding: vfs.readData("shaders/passthrough.vert"), as: UTF8.self)
        let frag = """
        #include "common_particles.h"
        #include "common_lighting.h"
        #include "common_foliage.h"
        uniform sampler2D g_Texture0;
        varying vec2 v_TexCoord;
        void main() {
            vec2 off = ComputeFoliageOffset(v_TexCoord, g_Time, 1.0, 0.01);
            float ang = atan(off.y, off.x + 0.001);
            float m = fmod(abs(ang), 1.0);
            float r = rcp(1.0 + m);
            float k = mad(r, 0.5, 0.5);
            vec4 c = texSample2D(g_Texture0, v_TexCoord + off);
            vec3 shifted = rgb2hsv(c.rgb);
            shifted.x = frac(shifted.x + 0.1);
            c.rgb = lerp(c, hsv2rgb(shifted), 0.5);
            c.rgb = min(c, vec3(1.0));
            clip(c.a - 0.01);
            gl_FragColor = vec4(srgb2linear(c.rgb) * k, c.a);
        }
        """
        let p = try t.transpile(vertexSource: vert, fragmentSource: frag)
        let compiled = try await compiler.compile(p)
        _ = try await compiler.makeRenderPipeline(for: compiled)
    }
}

private struct Effect: Decodable {
    struct Pass: Decodable { let material: String }
    let passes: [Pass]
    let dependencies: [String]
}
private struct Material: Decodable {
    struct Pass: Decodable { let shader: String }
    let passes: [Pass]
}
