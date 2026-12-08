import Foundation
import KabeCore

/// Original MIT assets. Mount after project, package and official asset mounts.
public struct BuiltinAssetsProvider: VFSMount, Sendable {
    public let mountName = "kabe-builtin"
    public static let effectNames = BuiltinEffect.bodies.keys.sorted()
    public static let baseShaders = ["genericimage", "genericimage1", "genericimage2", "genericimage3", "genericimage4",
                                     "genericparticle", "generic3d", "passthrough",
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
        #define M_PI 3.14159265359
        #define M_PI_HALF 1.57079632679
        #define M_PI_2 6.28318530718
        #define SQRT_2 1.41421356237
        #define SQRT_3 1.73205080756
        vec2 rotate2D(vec2 p, float angle) {
            float c = cos(angle), s = sin(angle);
            return vec2(c*p.x-s*p.y,s*p.x+c*p.y);
        }
        vec2 rotateVec2(vec2 p, float angle) { return rotate2D(p, angle); }
        vec2 rotateVec2(vec4 p, float angle) { return rotate2D(p.xy, angle); }
        float GetLuminance(vec3 color) { return dot(color, vec3(0.2126, 0.7152, 0.0722)); }
        float greyscale(vec3 color) { return dot(color, vec3(0.11, 0.59, 0.3)); }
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
        vec3 srgb2linear(vec3 c) { return pow(max(c, vec3(0.0)), vec3(2.2)); }
        vec3 linear2srgb(vec3 c) { return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2)); }
        vec3 rgb2hsl(vec3 c) {
            vec3 hsv = rgb2hsv(c);
            float l = hsv.z * (1.0 - hsv.y * 0.5);
            float s = (l <= 0.0001 || l >= 0.9999) ? 0.0 : (hsv.z - l) / min(l, 1.0 - l);
            return vec3(hsv.x, s, l);
        }
        vec3 hsl2rgb(vec3 c) {
            float v = c.z + c.y * min(c.z, 1.0 - c.z);
            float s = v <= 0.0001 ? 0.0 : 2.0 * (1.0 - c.z / v);
            return hsv2rgb(vec3(c.x, s, v));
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
        float ConvertSampleR8(vec4 sample) { return sample.r; }
        vec2 ConvertSampleRG88(vec4 sample) { return sample.rg; }
        float ConvertSampleA8(vec4 sample) { return sample.a; }
        vec4 ConvertTexture0Format(vec4 sample) { return sample; }
        """)
        put("shaders/common_vertex.h", """
        #pragma once
        #include "common.h"
        vec4 ProjectVertex(mat4 mvp, vec3 pos) { return mul(vec4(pos,1.0),mvp); }
        vec2 ApplyUVTransform(vec2 uv, vec4 rotation, vec2 translation) {
            return vec2(uv.x * rotation.x + uv.y * rotation.z,
                        uv.x * rotation.y + uv.y * rotation.w) + translation;
        }
        """)
        put("shaders/common.hlsli", """
        #pragma once
        #include "common.h"
        """)
        put("shaders/common_color.h", """
        #pragma once
        #include "common.h"
        """)
        put("shaders/common_lighting.h", """
        #pragma once
        #include "common.h"
        vec3 ComputeLambert(vec3 normal, vec3 lightDir, vec3 lightColor) {
            return lightColor * max(dot(normalize(normal), normalize(lightDir)), 0.0);
        }
        """)
        put("shaders/common_pbr.h", """
        #pragma once
        #include "common_lighting.h"
        """)
        put("shaders/common_shadows.h", """
        #pragma once
        #include "common.h"
        float ComputeShadowFactor(vec2 uv) { return 1.0; }
        """)
        put("shaders/common_foliage.h", """
        #pragma once
        #include "common.h"
        vec2 ComputeFoliageOffset(vec2 uv, float time, float speed, float strength) {
            return vec2(sin(time * speed + uv.y * 6.2831853), cos(time * speed * 0.7 + uv.x * 6.2831853)) * strength;
        }
        """)
        put("shaders/common_audio.h", """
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
        vec4 Desaturate(vec3 color, float amount) {
            vec3 grey = vec3(dot(color, vec3(0.30, 0.59, 0.11)));
            return vec4(lerp(color, grey, amount), 1.0);
        }
        vec3 RGBToHSL(vec3 color) {
            float hi = max(max(color.r, color.g), color.b);
            float lo = min(min(color.r, color.g), color.b);
            float chroma = hi - lo;
            float light = (hi + lo) * 0.5;
            float hue = 0.0;
            float sat = 0.0;
            if (chroma > 0.0) {
                sat = chroma / max(1.0 - abs(2.0 * light - 1.0), 0.0001);
                if (hi == color.r) hue = (color.g - color.b) / chroma;
                else if (hi == color.g) hue = (color.b - color.r) / chroma + 2.0;
                else hue = (color.r - color.g) / chroma + 4.0;
                hue = frac(hue / 6.0);
            }
            return vec3(hue, sat, light);
        }
        float HueToRGB(float f1, float f2, float hue) {
            float h = hue;
            if (h < 0.0) h += 1.0;
            else if (h > 1.0) h -= 1.0;
            if (h < 1.0 / 6.0) return f1 + (f2 - f1) * 6.0 * h;
            if (h < 1.0 / 2.0) return f2;
            if (h < 2.0 / 3.0) return f1 + (f2 - f1) * (2.0 / 3.0 - h) * 6.0;
            return f1;
        }
        vec3 HSLToRGB(vec3 hsl) {
            float light = hsl.z;
            float sat = hsl.y;
            float f2 = light < 0.5 ? light * (1.0 + sat) : (light + sat) - (sat * light);
            float f1 = 2.0 * light - f2;
            return vec3(HueToRGB(f1, f2, hsl.x + (1.0 / 3.0)), HueToRGB(f1, f2, hsl.x), HueToRGB(f1, f2, hsl.x - (1.0 / 3.0)));
        }
        float BlendSoftLightChannel(float base, float blend) {
            if (blend < 0.5) return 2.0 * base * blend + base * base * (1.0 - 2.0 * blend);
            return sqrt(max(base, 0.0)) * (2.0 * blend - 1.0) + 2.0 * base * (1.0 - blend);
        }
        float BlendOverlayChannel(float base, float blend) {
            if (base < 0.5) return 2.0 * base * blend;
            return 1.0 - 2.0 * (1.0 - base) * (1.0 - blend);
        }
        float BlendColorDodgeChannel(float base, float blend) {
            if (blend >= 1.0) return 1.0;
            return min(base / max(1.0 - blend, 0.0001), 1.0);
        }
        float BlendColorBurnChannel(float base, float blend) {
            if (blend <= 0.0) return 0.0;
            return max(1.0 - (1.0 - base) / max(blend, 0.0001), 0.0);
        }
        float BlendReflectChannel(float base, float blend) {
            if (blend >= 1.0) return 1.0;
            return min(base * base / max(1.0 - blend, 0.0001), 1.0);
        }
        float BlendVividLightChannel(float base, float blend) {
            if (blend < 0.5) return BlendColorBurnChannel(base, 2.0 * blend);
            return BlendColorDodgeChannel(base, 2.0 * (blend - 0.5));
        }
        float BlendLinearLightChannel(float base, float blend) {
            if (blend < 0.5) return max(base + 2.0 * blend - 1.0, 0.0);
            return min(base + 2.0 * (blend - 0.5), 1.0);
        }
        float BlendPinLightChannel(float base, float blend) {
            if (blend < 0.5) return min(base, 2.0 * blend);
            return max(base, 2.0 * (blend - 0.5));
        }
        float BlendHardMixChannel(float base, float blend) {
            return BlendVividLightChannel(base, blend) < 0.5 ? 0.0 : 1.0;
        }
        vec3 BlendDarken(vec3 a, vec3 b) { return min(a, b); }
        vec3 BlendMultiply(vec3 a, vec3 b) { return a * b; }
        vec3 BlendLighten(vec3 a, vec3 b) { return max(a, b); }
        vec3 BlendScreen(vec3 a, vec3 b) { return 1.0 - (1.0 - a) * (1.0 - b); }
        vec3 BlendNormal(vec3 a, vec3 b) { return b; }
        vec3 BlendAdd(vec3 a, vec3 b) { return min(a + b, vec3(1.0)); }
        vec3 BlendLinearDodge(vec3 a, vec3 b) { return min(a + b, vec3(1.0)); }
        vec3 BlendColorBurn(vec3 a, vec3 b) {
            return vec3(BlendColorBurnChannel(a.r, b.r), BlendColorBurnChannel(a.g, b.g), BlendColorBurnChannel(a.b, b.b));
        }
        vec3 BlendLinearBurn(vec3 a, vec3 b) { return max(a + b - 1.0, vec3(0.0)); }
        vec3 BlendColorDodge(vec3 a, vec3 b) {
            return vec3(BlendColorDodgeChannel(a.r, b.r), BlendColorDodgeChannel(a.g, b.g), BlendColorDodgeChannel(a.b, b.b));
        }
        vec3 BlendOverlay(vec3 a, vec3 b) {
            return vec3(BlendOverlayChannel(a.r, b.r), BlendOverlayChannel(a.g, b.g), BlendOverlayChannel(a.b, b.b));
        }
        vec3 BlendHardLight(vec3 a, vec3 b) { return BlendOverlay(b, a); }
        vec3 BlendSoftLight(vec3 a, vec3 b) {
            return vec3(BlendSoftLightChannel(a.r, b.r), BlendSoftLightChannel(a.g, b.g), BlendSoftLightChannel(a.b, b.b));
        }
        vec3 BlendAverage(vec3 a, vec3 b) { return (a + b) * 0.5; }
        vec3 BlendNegation(vec3 a, vec3 b) { return vec3(1.0) - abs(vec3(1.0) - a - b); }
        vec3 BlendPhoenix(vec3 a, vec3 b) { return min(a, b) - max(a, b) + vec3(1.0); }
        vec3 BlendDifference(vec3 a, vec3 b) { return abs(a - b); }
        vec3 BlendExclusion(vec3 a, vec3 b) { return a + b - 2.0 * a * b; }
        vec3 BlendSubtract(vec3 a, vec3 b) { return max(a - b, vec3(0.0)); }
        vec3 BlendReflect(vec3 a, vec3 b) {
            return vec3(BlendReflectChannel(a.r, b.r), BlendReflectChannel(a.g, b.g), BlendReflectChannel(a.b, b.b));
        }
        vec3 BlendGlow(vec3 a, vec3 b) { return BlendReflect(b, a); }
        vec3 BlendVividLight(vec3 a, vec3 b) {
            return vec3(BlendVividLightChannel(a.r, b.r), BlendVividLightChannel(a.g, b.g), BlendVividLightChannel(a.b, b.b));
        }
        vec3 BlendLinearLight(vec3 a, vec3 b) {
            return vec3(BlendLinearLightChannel(a.r, b.r), BlendLinearLightChannel(a.g, b.g), BlendLinearLightChannel(a.b, b.b));
        }
        vec3 BlendPinLight(vec3 a, vec3 b) {
            return vec3(BlendPinLightChannel(a.r, b.r), BlendPinLightChannel(a.g, b.g), BlendPinLightChannel(a.b, b.b));
        }
        vec3 BlendHardMix(vec3 a, vec3 b) {
            return vec3(BlendHardMixChannel(a.r, b.r), BlendHardMixChannel(a.g, b.g), BlendHardMixChannel(a.b, b.b));
        }
        vec3 BlendHue(vec3 a, vec3 b) {
            vec3 ah = RGBToHSL(a), bh = RGBToHSL(b);
            return HSLToRGB(vec3(bh.x, ah.y, ah.z));
        }
        vec3 BlendSaturation(vec3 a, vec3 b) {
            vec3 ah = RGBToHSL(a), bh = RGBToHSL(b);
            return HSLToRGB(vec3(ah.x, bh.y, ah.z));
        }
        vec3 BlendColor(vec3 a, vec3 b) {
            vec3 ah = RGBToHSL(a), bh = RGBToHSL(b);
            return HSLToRGB(vec3(bh.x, bh.y, ah.z));
        }
        vec3 BlendLuminosity(vec3 a, vec3 b) {
            vec3 ah = RGBToHSL(a), bh = RGBToHSL(b);
            return HSLToRGB(vec3(ah.x, ah.y, bh.z));
        }
        vec3 BlendTint(vec3 a, vec3 b) { return vec3(max(a.r, max(a.g, a.b))) * b; }
        #define BlendOpacity(base, blend, F, O) (lerp((base), F((base), (blend)), (O)))
        vec3 ApplyBlending(int mode, vec3 a, vec3 b, float amount) {
            vec3 value = b;
            if (mode == 1) value = BlendDarken(a, b);
            else if (mode == 2) value = BlendMultiply(a, b);
            else if (mode == 3) value = BlendColorBurn(a, b);
            else if (mode == 4) value = BlendLinearBurn(a, b);
            else if (mode == 5) return BlendDarken(a, b);
            else if (mode == 6) value = BlendLighten(a, b);
            else if (mode == 7) value = BlendScreen(a, b);
            else if (mode == 8) value = BlendColorDodge(a, b);
            else if (mode == 9) value = BlendAdd(a, b);
            else if (mode == 10) return BlendLighten(a, b);
            else if (mode == 11) value = BlendOverlay(a, b);
            else if (mode == 12) value = BlendSoftLight(a, b);
            else if (mode == 13) value = BlendHardLight(a, b);
            else if (mode == 14) value = BlendVividLight(a, b);
            else if (mode == 15) value = BlendLinearLight(a, b);
            else if (mode == 16) value = BlendPinLight(a, b);
            else if (mode == 17) value = BlendHardMix(a, b);
            else if (mode == 18) value = BlendDifference(a, b);
            else if (mode == 19) value = BlendExclusion(a, b);
            else if (mode == 20) value = BlendLinearBurn(a, b);
            else if (mode == 21) value = BlendReflect(a, b);
            else if (mode == 22) value = BlendGlow(a, b);
            else if (mode == 23) value = BlendPhoenix(a, b);
            else if (mode == 24) value = BlendAverage(a, b);
            else if (mode == 25) value = BlendNegation(a, b);
            else if (mode == 26) value = BlendHue(a, b);
            else if (mode == 27) value = BlendSaturation(a, b);
            else if (mode == 28) value = BlendColor(a, b);
            else if (mode == 29) value = BlendLuminosity(a, b);
            else if (mode == 30) value = BlendTint(a, b);
            else if (mode == 31) return a + b * amount;
            return lerp(a, value, amount);
        }
        vec3 ApplyBlending(float mode, vec3 a, vec3 b, float amount) {
            return ApplyBlending(int(mode + 0.5), a, b, amount);
        }
        #define BlendLinearDodge(base, blend) min((base) + (blend), vec3(1.0))
        """)
        put("shaders/common_composite.h", """
        #pragma once
        #include "common_blending.h"
        #ifndef COMPOSITE
        #define COMPOSITE 0
        #endif
        #ifndef BLENDMODE
        #define BLENDMODE 0
        #endif
        #ifndef COMPOSITEMONO
        #define COMPOSITEMONO 0
        #endif
        #if COMPOSITE != 0
        uniform vec2 g_CompositeOffset; // {"material":"offset","default":"0 0"}
        uniform float g_CompositeAlpha; // {"material":"compositealpha","default":1.0}
        #if COMPOSITEMONO
        uniform vec3 g_CompositeColor; // {"material":"compositecolor","type":"color","default":"1 1 1"}
        #endif
        #endif
        vec2 ApplyCompositeOffset(vec2 uv, vec2 resolution) {
        #if COMPOSITE != 0
            return uv - g_CompositeOffset / max(resolution, vec2(1.0));
        #else
            return uv;
        #endif
        }
        vec4 ApplyComposite(vec4 base, vec4 effect) {
        #if COMPOSITE == 0
            return effect;
        #else
            vec4 src = effect;
        #if COMPOSITEMONO
            src.rgb = vec3(GetLuminance(src.rgb)) * g_CompositeColor;
        #endif
            float alpha = saturate(src.a * g_CompositeAlpha);
        #if COMPOSITE == 1
            vec3 blended = ApplyBlending(BLENDMODE, base.rgb, src.rgb, alpha);
            return vec4(blended, max(base.a, alpha));
        #elif COMPOSITE == 2
            vec3 outRgb = mix(src.rgb * g_CompositeAlpha, base.rgb, base.a);
            return vec4(outRgb, max(base.a, alpha));
        #elif COMPOSITE == 3
            return vec4(base.rgb, base.a * (1.0 - alpha));
        #else
            return src;
        #endif
        #endif
        }
        """)
        put("shaders/common_particles.h", """
        #pragma once
        #include "common_vertex.h"
        vec2 ParticleCorner(vec2 corner, vec2 size, float rotation) { return rotate2D((corner-0.5)*size,rotation); }
        vec2 ComputeParticleUV(vec2 uv, vec4 rotation, vec2 translation) {
            return ApplyUVTransform(uv, rotation, translation);
        }
        vec3 ApplyParticleLighting(vec3 color, vec3 ambient) {
            return color * max(ambient, vec3(0.0));
        }
        """)
        shader("passthrough", clipVertex, sampleFragment)
        shader("genericimage", image4Vertex, image4Fragment)
        shader("genericimage1", image4Vertex, image4Fragment)
        shader("genericimage2", imageVertex, sampleFragment)
        shader("genericimage3", image4Vertex, image4Fragment)
        shader("genericimage4", image4Vertex, image4Fragment)
        shader("genericparticle", """
        #include "common_particles.h"
        attribute vec3 a_Position; attribute vec2 a_TexCoord; attribute vec4 a_Color;
        varying vec2 v_TexCoord; varying vec4 v_Color;
        uniform mat4 g_ModelViewProjectionMatrix;
        void main() { gl_Position = ProjectVertex(g_ModelViewProjectionMatrix,a_Position); v_TexCoord=a_TexCoord; v_Color=a_Color; }
        """, """
        // [COMBO] {"combo":"REFRACT","type":"options","default":0}
        uniform sampler2D g_Texture0; varying vec2 v_TexCoord; varying vec4 v_Color;
        uniform float g_Overbright; // {"material":"ui_editor_properties_overbright","default":1.0}
        #if REFRACT
        uniform sampler2D g_Texture1;
        uniform float g_RefractAmount; // {"material":"ui_editor_properties_refract_amount","default":0.05}
        #endif
        void main() {
        #if REFRACT
            vec2 n = texSample2D(g_Texture1, v_TexCoord).xy * 2.0 - 1.0;
            float rim = saturate(length(n) * abs(g_RefractAmount) * 4.0);
            vec4 c = texSample2D(g_Texture0, v_TexCoord) * v_Color;
            gl_FragColor = vec4(c.rgb * max(0.0, g_Overbright), c.a * rim);
        #else
            vec4 c = texSample2D(g_Texture0, v_TexCoord) * v_Color;
            gl_FragColor = vec4(c.rgb * max(0.0, g_Overbright), c.a);
        #endif
        }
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
            let extra = BuiltinEffect.extraDeclarations[name] ?? (secondary ? "uniform sampler2D g_Texture1;" : "")
            shader(path, clipVertex, fragment(body, extra: extra))
            let mat = "materials/\(path).json"
            put("\(path)/effect.json", """
            {"name":"\(name)","group":"Kabe","passes":[{"material":"\(mat)"}],
             "dependencies":["\(mat)","shaders/\(path).vert","shaders/\(path).frag"]}
            """)
            let textures = BuiltinEffect.defaultTextures[name] ?? (secondary ? "[null,\"util/white\"]" : "[null]")
            put(mat, """
            {"passes":[{"shader":"\(path)","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":\(textures)}]}
            """)
        }
        put("models/util/solidlayer.json", #"{"material":"materials/util/solidlayer.json","autosize":true,"solid":true}"#)
        put("models/util/fullscreenlayer.json", #"{"material":"materials/util/fullscreenlayer.json","fullscreen":true}"#)
        put("models/util/composelayer.json", #"{"material":"materials/util/composelayer.json","autosize":true}"#)
        put("models/util/textlayer.json", #"{"material":"materials/util/solidlayer.json","autosize":true}"#)
        put("models/util/quad.json", #"{"material":"materials/util/solidlayer.json","autosize":true}"#)
        put("models/util/plane.json", #"{"material":"materials/util/solidlayer.json","autosize":true}"#)
        put("materials/util/composelayer.json", #"{"passes":[{"shader":"genericimage2","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":[null]}]}"#)
        put("materials/util/solidlayer.json", #"{"passes":[{"shader":"genericimage2","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":["util/white"]}]}"#)
        put("materials/util/solidlayer_instance.json", #"{"passes":[{"shader":"genericimage2","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":["util/white"]}]}"#)
        put("materials/util/fullscreenlayer.json", #"{"passes":[{"shader":"passthrough","blending":"normal","cullmode":"nocull","depthtest":"disabled","depthwrite":"disabled","textures":[null]}]}"#)
        for (name, rgb) in ["white": [255,255,255], "black": [0,0,0], "normal": [128,128,255], "noflow": [128,128,0]] {
            files["materials/util/\(name).tex"] = solidTexture(rgb.map(UInt8.init))
        }
        files["materials/util/transparent.tex"] = solidTextureRGBA([0, 0, 0, 0])
        files["materials/util/black_transparent.tex"] = solidTextureRGBA([0, 0, 0, 0])
        let noiseTex = noiseTexture(size: 128)
        files["materials/util/noise.tex"] = noiseTex
        files["materials/util/clouds_256.tex"] = noiseTex
        let softDot = BuiltinParticleTextures.softParticleTexture()
        let ribbonTex = BuiltinParticleTextures.beamSmokeRibbonTexture()
        let debrisTex = BuiltinParticleTextures.debrisSpritesheet()
        let petalsTex = BuiltinParticleTextures.petalsSpritesheet()
        let fog1Tex = BuiltinParticleTextures.fogTexture(variant: 0)
        let fog3Tex = BuiltinParticleTextures.fogTexture(variant: 1)
        let fireTex = BuiltinParticleTextures.fireTexture()
        let dropTex = BuiltinParticleTextures.raindropTexture()
        let rainSheetTex = BuiltinParticleTextures.rainSheetTexture()
        let haloTex = BuiltinParticleTextures.haloTexture(sharpCore: false)
        let haloSparkTex = BuiltinParticleTextures.haloTexture(sharpCore: true)
        let shaftTex = BuiltinParticleTextures.lightShaftTexture()
        files["materials/particle/soft.tex"] = softDot
        files["materials/particle/particle_soft.tex"] = softDot
        files["materials/particle/circle.tex"] = softDot
        files["materials/particle/halo.tex"] = haloTex
        files["materials/particle/halo_2.tex"] = haloSparkTex
        files["materials/particle/beam/beam_1.tex"] = ribbonTex
        files["materials/particle/debris/debris1.tex"] = debrisTex
        files["materials/particle/nature/rosepetals.tex"] = petalsTex
        files["materials/particle/nature/rain1.tex"] = rainSheetTex
        files["materials/particle/fog/fog1.tex"] = fog1Tex
        files["materials/particle/fog/fog3.tex"] = fog3Tex
        files["materials/particle/smoke.tex"] = fog1Tex
        files["materials/particle/smoke/smoke2.tex"] = fog1Tex
        files["materials/particle/fire/fire1.tex"] = fireTex
        files["materials/particle/drop.tex"] = dropTex
        files["materials/particle/light_shafts.tex"] = shaftTex
        files["materials/particle/light/light_shafts_6.tex"] = shaftTex
        return MemoryVFSMount(name: "kabe-builtin", files: files)
    }()

    static let clipVertex = """
    attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 v_TexCoord;
    void main() { gl_Position=vec4(a_Position,1.0); v_TexCoord=a_TexCoord; }
    """
    static let imageVertex = """
    #include "common_vertex.h"
    // [COMBO] {"combo":"SKINNING","type":"options","default":0}
    uniform mat4 g_ModelViewProjectionMatrix;
    attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 v_TexCoord;
    #if SKINNING
    uniform mat4 g_Bones[128]; attribute uvec4 a_BoneIndices; attribute vec4 a_BoneWeights;
    #endif
    void main() {
        vec4 p=vec4(a_Position,1.0);
    #if SKINNING
        mat4 skin=g_Bones[a_BoneIndices.x]*a_BoneWeights.x+g_Bones[a_BoneIndices.y]*a_BoneWeights.y+
                  g_Bones[a_BoneIndices.z]*a_BoneWeights.z+g_Bones[a_BoneIndices.w]*a_BoneWeights.w;
        p=mul(p,skin);
    #endif
        gl_Position=mul(p,g_ModelViewProjectionMatrix); v_TexCoord=a_TexCoord;
    }
    """
    static let image4Vertex = """
    #include "common_vertex.h"
    // [COMBO] {"combo":"SKINNING","type":"options","default":0}
    uniform mat4 g_ModelViewProjectionMatrix;
    attribute vec3 a_Position; attribute vec4 a_TexCoord; varying vec4 v_TexCoord;
    #if SKINNING
    uniform mat4 g_Bones[128]; attribute uvec4 a_BoneIndices; attribute vec4 a_BoneWeights;
    #endif
    void main() {
        vec4 p=vec4(a_Position,1.0);
    #if SKINNING
        mat4 skin=g_Bones[a_BoneIndices.x]*a_BoneWeights.x+g_Bones[a_BoneIndices.y]*a_BoneWeights.y+
                  g_Bones[a_BoneIndices.z]*a_BoneWeights.z+g_Bones[a_BoneIndices.w]*a_BoneWeights.w;
        p=mul(p,skin);
    #endif
        gl_Position=mul(p,g_ModelViewProjectionMatrix); v_TexCoord=a_TexCoord;
    }
    """
    static let sampleFragment = """
    uniform sampler2D g_Texture0; varying vec2 v_TexCoord;
    void main() { gl_FragColor=texSample2D(g_Texture0,v_TexCoord); }
    """
    static let image4Fragment = """
    uniform sampler2D g_Texture0; varying vec4 v_TexCoord;
    void main() { gl_FragColor=texSample2D(g_Texture0,v_TexCoord.xy); }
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
        p=mul(p,skin); n=mul(n,mat3(skin));
    #endif
        gl_Position=mul(p,g_ModelViewProjectionMatrix); v_Normal=mul(n,mat3(g_ModelMatrix)); v_TexCoord=a_TexCoord;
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
        solidTextureRGBA(rgb + [255])
    }

    private static func solidTextureRGBA(_ rgba: [UInt8]) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        ints([0, 2, 1, 1, 1, 1, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, 1, 1, 4]); d.append(contentsOf: rgba)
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
}
