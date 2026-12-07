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
        float GetLuminance(vec3 color) { return dot(color, vec3(0.2126, 0.7152, 0.0722)); }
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
        put("shaders/common_blending.h", """
        #pragma once
        #include "common.h"
        vec3 BlendScreen(vec3 a, vec3 b) { return 1.0-(1.0-a)*(1.0-b); }
        vec3 BlendMultiply(vec3 a, vec3 b) { return a*b; }
        vec3 BlendOverlay(vec3 a, vec3 b) { return lerp(2.0*a*b,1.0-2.0*(1.0-a)*(1.0-b),step(vec3(0.5),a)); }
        vec3 ApplyBlending(int mode, vec3 a, vec3 b, float amount) {
            vec3 value = mode == 1 ? BlendMultiply(a,b) : mode == 2 ? BlendScreen(a,b) : mode == 3 ? BlendOverlay(a,b) : b;
            return lerp(a,value,amount);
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
        for (name, rgb) in ["white": [255,255,255], "black": [0,0,0], "normal": [128,128,255]] {
            files["materials/util/\(name).tex"] = solidTexture(rgb.map(UInt8.init))
        }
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
}
