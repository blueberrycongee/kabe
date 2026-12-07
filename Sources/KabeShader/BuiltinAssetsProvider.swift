import Foundation
import KabeCore

/// Original MIT assets. Mount after project, package and official asset mounts.
public struct BuiltinAssetsProvider: VFSMount, Sendable {
    public let mountName = "kabe-builtin"
    public static let effectNames = BuiltinEffect.bodies.keys.sorted()
    public static let baseShaders = ["genericimage2", "genericimage4", "genericparticle", "generic3d", "passthrough",
                                     "effects/downsample_quarter_bloom", "effects/blur_gaussian", "effects/combine", "text"]
    public init() {}
    public func exists(_ normalizedPath: String) -> Bool { Self.mount.exists(VFSPath.normalize(normalizedPath)) }
    public func readData(_ normalizedPath: String) throws -> Data { try Self.mount.readData(VFSPath.normalize(normalizedPath)) }
    public func listFiles(prefix: String) -> [String] { Self.mount.listFiles(prefix: prefix) }

    private static let mount: MemoryVFSMount = {
        var files: [String: Data] = [:]
        func put(_ path: String, _ text: String) { files[path] = Data(text.utf8) }
        func shader(_ path: String, _ vertex: String, _ fragment: String) {
            put("shaders/\(path).vert", vertex); put("shaders/\(path).frag", fragment)
        }
        put("shaders/common.h", """
        #pragma once
        vec2 rotate2D(vec2 p, float angle) {
            float c = cos(angle), s = sin(angle);
            return vec2(c*p.x-s*p.y,s*p.x+c*p.y);
        }
        vec2 rotateVec2(vec2 p, float angle) { return rotate2D(p, angle); }
        float GetLuminance(vec3 color) { return dot(color, vec3(0.2126, 0.7152, 0.0722)); }
        float greyscale(vec3 color) { return dot(color, vec3(0.299, 0.587, 0.114)); }
        vec3 rgb2hsv(vec3 c) {
            vec4 K = vec4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
            vec4 p = lerp(vec4(c.bg, K.wz), vec4(c.gb, K.xy), step(c.b, c.g));
            vec4 q = lerp(vec4(p.xyw, c.r), vec4(c.r, p.yzx), step(p.x, c.r));
            float d = q.x - min(q.w, q.y);
            float e = 1.0e-10;
            return vec3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
        }
        vec3 hsv2rgb(vec3 c) {
            vec4 K = vec4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
            vec3 p = abs(frac(c.xxx + K.xyz) * 6.0 - K.www);
            return c.z * lerp(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
        }
        float kHash(vec2 p) { return frac(sin(dot(p,vec2(127.1,311.7))) * 43758.5453); }
        float kNoise(vec2 p) {
            vec2 i = floor(p), f = frac(p); f = f*f*(3.0-2.0*f);
            return lerp(lerp(kHash(i), kHash(i+vec2(1,0)), f.x),
                        lerp(kHash(i+vec2(0,1)), kHash(i+vec2(1,1)), f.x), f.y);
        }
        """)
        put("shaders/common_fragment.h", """
        #pragma once
        #include "common.h"
        vec2 TexelSize(vec4 resolution) { return 1.0 / max(resolution.xy, vec2(1.0)); }
        vec4 SamplePremultiplied(sampler2D tex, vec2 uv) {
            vec4 c = texSample2D(tex, uv); return vec4(c.rgb*c.a,c.a);
        }
        """)
        put("shaders/common_vertex.h", """
        #pragma once
        #include "common.h"
        vec4 ProjectVertex(mat4 mvp, vec3 pos) { return mul(mvp,vec4(pos,1.0)); }
        vec2 ApplyUVTransform(vec2 uv, vec4 rotation, vec2 translation) {
            return vec2(dot(uv,rotation.xy), dot(uv,rotation.zw)) + translation;
        }
        """)
        put("shaders/common.hlsli", """
        #pragma once
        #include "common.h"
        """)
        put("shaders/common_blur.h", """
        #pragma once
        #include "common.h"
        vec4 blur3a(vec2 uv, vec2 dir) {
            vec4 c = texSample2D(g_Texture0, uv) * 0.5;
            c += texSample2D(g_Texture0, uv + dir) * 0.25;
            c += texSample2D(g_Texture0, uv - dir) * 0.25;
            return c;
        }
        vec4 blur7a(vec2 uv, vec2 dir) {
            vec4 c = texSample2D(g_Texture0, uv) * 0.227027;
            c += (texSample2D(g_Texture0, uv + dir * 1.384615) + texSample2D(g_Texture0, uv - dir * 1.384615)) * 0.316216;
            c += (texSample2D(g_Texture0, uv + dir * 3.230769) + texSample2D(g_Texture0, uv - dir * 3.230769)) * 0.070270;
            return c;
        }
        vec4 blur13a(vec2 uv, vec2 dir) {
            vec4 c = texSample2D(g_Texture0, uv) * 0.1964825;
            c += (texSample2D(g_Texture0, uv + dir * 1.4117647) + texSample2D(g_Texture0, uv - dir * 1.4117647)) * 0.2969069;
            c += (texSample2D(g_Texture0, uv + dir * 3.2941176) + texSample2D(g_Texture0, uv - dir * 3.2941176)) * 0.0944703;
            c += (texSample2D(g_Texture0, uv + dir * 5.1764705) + texSample2D(g_Texture0, uv - dir * 5.1764705)) * 0.0103813;
            return c;
        }
        vec3 blur3(vec2 uv, vec2 dir) { return blur3a(uv, dir).rgb; }
        vec3 blur7(vec2 uv, vec2 dir) { return blur7a(uv, dir).rgb; }
        vec3 blur13(vec2 uv, vec2 dir) { return blur13a(uv, dir).rgb; }
        """)
        put("shaders/common_perspective.h", """
        #pragma once
        #include "common.h"
        mat3 squareToQuad(vec2 p0, vec2 p1, vec2 p2, vec2 p3) {
            vec2 d1 = p1 - p2;
            vec2 d2 = p3 - p2;
            vec2 d3 = p0 - p1 + p2 - p3;
            float denom = d1.x * d2.y - d2.x * d1.y;
            float invDenom = abs(denom) > 1e-6 ? 1.0 / denom : 0.0;
            float g = (d3.x * d2.y - d2.x * d3.y) * invDenom;
            float h = (d1.x * d3.y - d3.x * d1.y) * invDenom;
            float a = p1.x - p0.x + g * p1.x;
            float b = p3.x - p0.x + h * p3.x;
            float c = p0.x;
            float d = p1.y - p0.y + g * p1.y;
            float e = p3.y - p0.y + h * p3.y;
            float f = p0.y;
            return mat3(vec3(a, d, g), vec3(b, e, h), vec3(c, f, 1.0));
        }
        mat3 quadToSquare(vec2 p0, vec2 p1, vec2 p2, vec2 p3) {
            return inverse(squareToQuad(p0, p1, p2, p3));
        }
        """)
        put("shaders/common_blending.h", """
        #pragma once
        #include "common.h"
        vec3 BlendDarken(vec3 a, vec3 b) { return min(a, b); }
        vec3 BlendMultiply(vec3 a, vec3 b) { return a * b; }
        vec3 BlendLighten(vec3 a, vec3 b) { return max(a, b); }
        vec3 BlendScreen(vec3 a, vec3 b) { return 1.0 - (1.0 - a) * (1.0 - b); }
        vec3 BlendNormal(vec3 a, vec3 b) { return b; }
        vec3 BlendAdd(vec3 a, vec3 b) { return min(a + b, vec3(1.0)); }
        vec3 BlendLinearDodge(vec3 a, vec3 b) { return min(a + b, vec3(1.0)); }
        vec3 BlendColorBurn(vec3 a, vec3 b) { return clamp(1.0 - (1.0 - a) / max(b, vec3(0.0001)), 0.0, 1.0); }
        vec3 BlendLinearBurn(vec3 a, vec3 b) { return max(a + b - 1.0, vec3(0.0)); }
        vec3 BlendColorDodge(vec3 a, vec3 b) { return clamp(a / max(1.0 - b, vec3(0.0001)), 0.0, 1.0); }
        vec3 BlendHardLight(vec3 a, vec3 b) { return lerp(2.0 * a * b, 1.0 - 2.0 * (1.0 - a) * (1.0 - b), step(vec3(0.5), b)); }
        vec3 BlendAverage(vec3 a, vec3 b) { return (a + b) * 0.5; }
        vec3 BlendNegation(vec3 a, vec3 b) { return vec3(1.0) - abs(vec3(1.0) - a - b); }
        vec3 BlendPhoenix(vec3 a, vec3 b) { return min(a, b) - max(a, b) + vec3(1.0); }
        #define BlendOpacity(base, blend, F, O) (lerp((base), F((base), (blend)), (O)))
        vec3 BlendOverlay(vec3 a, vec3 b) { return lerp(2.0 * a * b, 1.0 - 2.0 * (1.0 - a) * (1.0 - b), step(vec3(0.5), a)); }
        vec3 BlendSoftLight(vec3 a, vec3 b) { return lerp(2.0 * a * b + a * a * (1.0 - 2.0 * b), sqrt(max(a, vec3(0.0))) * (2.0 * b - 1.0) + 2.0 * a * (1.0 - b), step(vec3(0.5), b)); }
        vec3 BlendDifference(vec3 a, vec3 b) { return abs(a - b); }
        vec3 BlendExclusion(vec3 a, vec3 b) { return a + b - 2.0 * a * b; }
        vec3 BlendSubtract(vec3 a, vec3 b) { return max(a - b, vec3(0.0)); }
        vec3 ApplyBlending(int mode, vec3 a, vec3 b, float amount) {
            vec3 value = b;
            if (mode == 1) value = BlendDarken(a, b);
            else if (mode == 2) value = BlendMultiply(a, b);
            else if (mode == 3) value = clamp(1.0 - (1.0 - a) / max(b, vec3(0.0001)), 0.0, 1.0);
            else if (mode == 4) value = max(a + b - 1.0, vec3(0.0));
            else if (mode == 6) value = BlendLighten(a, b);
            else if (mode == 7) value = BlendScreen(a, b);
            else if (mode == 8) value = clamp(a / max(1.0 - b, vec3(0.0001)), 0.0, 1.0);
            else if (mode == 9) value = a + b;
            else if (mode == 11) value = BlendOverlay(a, b);
            else if (mode == 12) value = BlendSoftLight(a, b);
            else if (mode == 13) value = BlendOverlay(b, a);
            else if (mode == 19) value = BlendDifference(a, b);
            else if (mode == 20) value = BlendExclusion(a, b);
            else if (mode == 21) value = BlendSubtract(a, b);
            return lerp(a, value, amount);
        }
        """)
        put("shaders/common_particles.h", """
        #pragma once
        #include "common_vertex.h"
        vec2 ParticleCorner(vec2 corner, vec2 size, float rotation) { return rotate2D((corner-0.5)*size,rotation); }
        """)
        shader("passthrough", clipVertex, sampleFragment)
        shader("genericimage2", imageVertex, sampleFragment)
        shader("genericimage4", imageVertex.replacingOccurrences(of: "vec2", with: "vec4"),
               sampleFragment.replacingOccurrences(of: "vec2 v_TexCoord", with: "vec4 v_TexCoord")
                .replacingOccurrences(of: ",v_TexCoord)", with: ",v_TexCoord.xy)"))
        shader("genericparticle", """
        #include "common_particles.h"
        attribute vec3 a_Position; attribute vec2 a_TexCoord; attribute vec4 a_Color;
        varying vec2 v_TexCoord; varying vec4 v_Color;
        uniform mat4 g_ModelViewProjectionMatrix;
        void main() { gl_Position = ProjectVertex(g_ModelViewProjectionMatrix,a_Position); v_TexCoord=a_TexCoord; v_Color=a_Color; }
        """, """
        uniform sampler2D g_Texture0; varying vec2 v_TexCoord; varying vec4 v_Color;
        void main() { gl_FragColor=texSample2D(g_Texture0,v_TexCoord)*v_Color; }
        """)
        shader("generic3d", meshVertex, """
        uniform sampler2D g_Texture0; varying vec2 v_TexCoord; varying vec3 v_Normal;
        void main() {
            vec4 c=texSample2D(g_Texture0,v_TexCoord);
            gl_FragColor=vec4(c.rgb*(0.3+0.7*max(dot(normalize(v_Normal),normalize(vec3(0.3,0.5,1))),0.0)),c.a);
        }
        """)
        shader("text", imageVertex, """
        uniform sampler2D g_Texture0; varying vec2 v_TexCoord;
        uniform vec4 g_Color; // {"material":"color","type":"color","default":"1 1 1 1"}
        void main() { gl_FragColor=vec4(g_Color.rgb,g_Color.a*texSample2D(g_Texture0,v_TexCoord).a); }
        """)
        shader("effects/downsample_quarter_bloom", clipVertex, fragment("""
        vec4 avg=(tap(uv+px)+tap(uv-px)+tap(uv+vec2(px.x,-px.y))+tap(uv+vec2(-px.x,px.y)))*0.25;
        c=vec4(max(avg.rgb-vec3(g_Threshold),vec3(0)),avg.a);
        """, extra: #"uniform float g_Threshold; // {"material":"threshold","default":0.65}"#))
        shader("effects/blur_gaussian", clipVertex, fragment("""
        vec2 d=px*g_Direction; c=tap(uv)*0.227027;
        c+=(tap(uv+d*1.384615)+tap(uv-d*1.384615))*0.316216;
        c+=(tap(uv+d*3.230769)+tap(uv-d*3.230769))*0.070270;
        """, extra: #"uniform vec2 g_Direction; // {"material":"direction","default":"1 0"}"#))
        shader("effects/combine", clipVertex, fragment("c.rgb+=texSample2D(g_Texture1,uv).rgb*s;", extra: "uniform sampler2D g_Texture1;"))

        for (name, body) in BuiltinEffect.bodies {
            let path = "effects/\(name)"
            let secondary = body.contains("g_Texture1")
            shader(path, clipVertex, fragment(body, extra: secondary ? "uniform sampler2D g_Texture1;" : ""))
            let mat = "materials/\(path).json"
            put("\(path)/effect.json", """
            {"name":"\(name)","group":"Kabe","passes":[{"material":"\(mat)"}],
             "dependencies":["\(mat)","shaders/\(path).vert","shaders/\(path).frag"]}
            """)
            let textures = secondary ? "[null,\"util/white\"]" : "[null]"
            put(mat, """
            {"passes":[{"shader":"\(path)","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":\(textures)}]}
            """)
        }
        put("models/util/solidlayer.json", #"{"material":"materials/util/solidlayer.json","autosize":true,"solid":true}"#)
        put("models/util/fullscreenlayer.json", #"{"material":"materials/util/fullscreenlayer.json","fullscreen":true}"#)
        put("models/util/composelayer.json", #"{"material":"materials/util/composelayer.json","autosize":true}"#)
        put("materials/util/composelayer.json", #"{"passes":[{"shader":"genericimage2","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":[null]}]}"#)
        put("materials/util/solidlayer.json", #"{"passes":[{"shader":"genericimage2","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":["util/white"]}]}"#)
        put("materials/util/solidlayer_instance.json", #"{"passes":[{"shader":"genericimage2","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":["util/white"]}]}"#)
        put("materials/util/fullscreenlayer.json", #"{"passes":[{"shader":"passthrough","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":[null]}]}"#)
        for (name, rgb) in ["white": [255,255,255], "black": [0,0,0], "normal": [128,128,255], "noflow": [128,128,0]] {
            files["materials/util/\(name).tex"] = solidTexture(rgb.map(UInt8.init))
        }
        let noiseTex = noiseTexture(size: 128)
        files["materials/util/noise.tex"] = noiseTex
        files["materials/util/clouds_256.tex"] = noiseTex
        let softDot = softParticleTexture(size: 32)
        let haloTex = haloTexture(size: 64)
        let shaftTex = lightShaftTexture(width: 64, height: 128)
        files["materials/particle/soft.tex"] = softDot
        files["materials/particle/halo.tex"] = haloTex
        files["materials/particle/light_shafts.tex"] = shaftTex
        for pTex in ["particle/beam/beam_1", "particle/debris/debris1", "particle/particle_soft", "particle/circle", "particle/smoke", "particle/halo_2"] {
            files["materials/\(pTex).tex"] = pTex.contains("halo") ? haloTex : softDot
        }
        files["materials/particle/light/light_shafts_6.tex"] = shaftTex
        return MemoryVFSMount(name: "kabe-builtin", files: files)
    }()

    static let clipVertex = """
    attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 v_TexCoord;
    void main() { gl_Position=vec4(a_Position,1.0); v_TexCoord=a_TexCoord; }
    """
    static let imageVertex = """
    #include "common_vertex.h"
    uniform mat4 g_ModelViewProjectionMatrix;
    attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 v_TexCoord;
    void main() { gl_Position=ProjectVertex(g_ModelViewProjectionMatrix,a_Position); v_TexCoord=a_TexCoord; }
    """
    static let sampleFragment = """
    uniform sampler2D g_Texture0; varying vec2 v_TexCoord;
    void main() { gl_FragColor=texSample2D(g_Texture0,v_TexCoord); }
    """
    static let meshVertex = """
    #include "common_vertex.h"
    // [COMBO] {"combo":"SKINNING","type":"options","default":0}
    attribute vec3 a_Position; attribute vec3 a_Normal; attribute vec2 a_TexCoord;
    uniform mat4 g_ModelViewProjectionMatrix; uniform mat4 g_ModelMatrix;
    varying vec2 v_TexCoord; varying vec3 v_Normal;
    #if SKINNING
    uniform mat4 g_Bones[128]; attribute uvec4 a_BoneIndices; attribute vec4 a_BoneWeights;
    #endif
    void main() {
        vec4 p=vec4(a_Position,1.0); vec3 n=a_Normal;
    #if SKINNING
        mat4 skin=g_Bones[a_BoneIndices.x]*a_BoneWeights.x+g_Bones[a_BoneIndices.y]*a_BoneWeights.y+
                  g_Bones[a_BoneIndices.z]*a_BoneWeights.z+g_Bones[a_BoneIndices.w]*a_BoneWeights.w;
        p=mul(skin,p); n=mul(mat3(skin),n);
    #endif
        gl_Position=mul(g_ModelViewProjectionMatrix,p); v_Normal=mul(mat3(g_ModelMatrix),n); v_TexCoord=a_TexCoord;
    }
    """

    static func fragment(_ body: String, extra: String) -> String {
        """
        #include "common_fragment.h"
        #include "common_blending.h"
        varying vec2 v_TexCoord; uniform sampler2D g_Texture0;
        uniform float g_Strength; // {"material":"strength","default":0.5,"range":[0,1]}
        uniform float g_Speed; // {"material":"speed","default":1}
        uniform vec3 g_Color; // {"material":"color","type":"color","default":"1 0.8 0.6"}
        \(extra)
        vec4 tap(vec2 uv) { return texSample2D(g_Texture0,uv); }
        void main() {
            vec2 uv=v_TexCoord, p=uv-0.5, px=TexelSize(g_Texture0Resolution);
            float s=g_Strength, t=g_Time*g_Speed;
            vec4 c=tap(uv);
            \(body)
            gl_FragColor=c;
        }
        """
    }

    private static func solidTexture(_ rgb: [UInt8]) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        ints([0, 2, 1, 1, 1, 1, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, 1, 1, 4]); d.append(contentsOf: rgb + [255])
        return d
    }

    private static func softParticleTexture(size: Int) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        let s = Int32(size)
        ints([0, 2, s, s, s, s, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, s, s, s * s * 4])
        var pixels: [UInt8] = []
        pixels.reserveCapacity(size * size * 4)
        let half = Double(size - 1) * 0.5
        for y in 0..<size {
            for x in 0..<size {
                let dx = (Double(x) - half) / half, dy = (Double(y) - half) / half
                let r = min(1.0, (dx * dx + dy * dy).squareRoot())
                let alpha = UInt8(max(0, min(255, Int(((1.0 - r) * (1.0 - r) * 255.0).rounded()))))
                pixels.append(contentsOf: [255, 255, 255, alpha])
            }
        }
        d.append(contentsOf: pixels)
        return d
    }

    private static func noiseTexture(size: Int) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        let s = Int32(size)
        ints([0, 0, s, s, s, s, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, s, s, s * s * 4])
        var state: UInt64 = 0x9E3779B97F4A7C15
        var pixels: [UInt8] = []
        pixels.reserveCapacity(size * size * 4)
        for _ in 0..<(size * size) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let r = UInt8((state >> 56) & 0xFF)
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let g = UInt8((state >> 56) & 0xFF)
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let b = UInt8((state >> 56) & 0xFF)
            pixels.append(contentsOf: [r, g, b, 255])
        }
        d.append(contentsOf: pixels)
        return d
    }

    private static func haloTexture(size: Int) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        let s = Int32(size)
        ints([0, 2, s, s, s, s, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, s, s, s * s * 4])
        var pixels: [UInt8] = []
        pixels.reserveCapacity(size * size * 4)
        let half = Double(size - 1) * 0.5
        for y in 0..<size {
            for x in 0..<size {
                let dx = (Double(x) - half) / half, dy = (Double(y) - half) / half
                let r = min(1.0, (dx * dx + dy * dy).squareRoot())
                let core = exp(-r * r * 14.0) * 0.9
                let aura = pow(max(0.0, 1.0 - r), 3.5) * 0.35
                let a = UInt8(max(0, min(255, Int((min(1.0, core + aura) * 255.0).rounded()))))
                pixels.append(contentsOf: [255, 255, 255, a])
            }
        }
        d.append(contentsOf: pixels)
        return d
    }

    private static func lightShaftTexture(width: Int, height: Int) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        let w = Int32(width), h = Int32(height)
        ints([0, 2, w, h, w, h, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, w, h, w * h * 4])
        var pixels: [UInt8] = []
        pixels.reserveCapacity(width * height * 4)
        for y in 0..<height {
            let v = Double(y) / Double(max(1, height - 1))
            let vFade = sin(v * .pi)
            for x in 0..<width {
                let u = abs(Double(x) / Double(max(1, width - 1)) * 2.0 - 1.0)
                let hFade = pow(max(0.0, 1.0 - u), 2.5)
                let a = UInt8(max(0, min(255, Int((hFade * vFade * 255.0).rounded()))))
                pixels.append(contentsOf: [255, 255, 255, a])
            }
        }
        d.append(contentsOf: pixels)
        return d
    }
}
