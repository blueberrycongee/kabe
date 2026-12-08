import Foundation

struct ShaderVariable: Equatable {
    let type: String
    let name: String
    let count: Int?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.count == rhs.count && Dialect.spell(lhs.type) == Dialect.spell(rhs.type)
    }
}

struct ShaderStage {
    var uniforms: [ShaderVariable] = [], attributes: [ShaderVariable] = [], varyings: [ShaderVariable] = []
    var colorOutput: String?
    var types: [[String]] = [], constants: [[String]] = [], privateVars: [[String]] = [], functions: [[String]] = []
    var uses = Set<String>()
    let vertex: Bool

    init(_ shader: PreprocessedShader, vertex: Bool) throws {
        self.vertex = vertex
        let tokens = ShaderTokens.scan(shader.source)
        var start = 0, braces = 0, parens = 0
        for (i, t) in tokens.enumerated() {
            switch t {
            case "(": parens += 1
            case ")": parens -= 1
            case "{": braces += 1
            case "}": braces -= 1
            default: break
            }
            guard parens >= 0, braces >= 0 else { throw shaderError("Unexpected '\(t)'") }
            guard parens == 0, braces == 0 else { continue }
            if t == "}", tokens[start..<i].firstIndex(of: "(").map({ $0 < (tokens[start..<i].firstIndex(of: "{") ?? i) }) == true,
               tokens[start] != "struct" {
                let fn = Array(tokens[start...i])
                functions.append(fn); uses.formUnion(fn); start = i + 1
            } else if t == ";" {
                try declaration(Array(tokens[start..<i])); start = i + 1
            }
        }
        guard start == tokens.count else { throw shaderError("Unterminated top-level declaration") }
        guard functions.contains(where: { $0.prefix(3).elementsEqual(["void", "main", "("]) }) else { throw shaderError("Missing void main()") }
    }

    private mutating func declaration(_ raw: [String]) throws {
        var t = raw.filter { !["highp", "mediump", "lowp", "smooth", "flat", "centroid", "noperspective", "invariant", "static"].contains($0) }
        if t.first == "layout", t.dropFirst().first == "(" {
            t.removeFirst(try ShaderTokens.arguments(t, open: 1).end)
        }
        guard let qualifier = t.first else { return }
        switch qualifier {
        case "precision": return
        case "struct":
            guard t.count > 3, t[2] == "{", let close = t.lastIndex(of: "}") else { throw shaderError("Expected named struct") }
            types.append(Array(t[...close]) + [";"])
            if close + 1 < t.count { privateVars.append([t[1]] + t.dropFirst(close + 1) + [";"]) }
            return
        case "const": constants.append(["constant"] + t.dropFirst() + [";"]); return
        case "uniform", "varying", "attribute", "in", "out": break
        default:
            // All definitions are inline members; forward declarations are redundant.
            if t.count > 2, t[2] == "(" { return }
            privateVars.append(t + [";"]); uses.formUnion(t); return
        }
        guard t.count >= 3 else { throw shaderError("Invalid \(qualifier) declaration") }
        let type = t[1]; var i = 2
        while i < t.count {
            let name = t[i]; i += 1
            guard ShaderTokens.identifier(name) else { throw shaderError("Expected \(type) identifier") }
            var count: Int?
            if i < t.count, t[i] == "[" {
                guard let end = t[i...].firstIndex(of: "]") else { throw shaderError("Unclosed \(name) array") }
                var expression = try IntegerExpression(Array(t[(i + 1)..<end]), macros: [:])
                let n = try expression.evaluate()
                guard (1...65536).contains(n) else { throw shaderError("Invalid \(name) array length") }
                count = n; i = end + 1
            }
            let v = ShaderVariable(type: type, name: name, count: count)
            if qualifier == "uniform" { uniforms.append(v) }
            else if qualifier == "attribute" || (qualifier == "in" && vertex) { attributes.append(v) }
            else if qualifier == "out" && !vertex {
                guard colorOutput == nil, type == "vec4" || type == "float4" else { throw shaderError("Expected one vec4 fragment output") }
                colorOutput = name
            } else { varyings.append(v) }
            if i < t.count {
                guard t[i] == "," else { throw shaderError("Unexpected \(t[i]) after \(name)") }
                i += 1
            }
        }
    }
}

enum Dialect {
    private static let reserved: Set<String> = [
        "sample", "half", "point", "texture", "sampler", "device", "constant", "thread", "union", "kernel", "vertex",
        "fragment", "threadgroup", "metal", "class", "template", "operator", "namespace", "alignas", "unsigned",
        "short", "long", "char", "signed", "auto", "this", "main", "public", "private", "new", "delete", "using",
    ]
    static let names: [String: String] = {
        var map = ["frac": "fract", "lerp": "kabeMix", "mix": "kabeMix", "min": "kabeMin", "max": "kabeMax", "step": "kabeStep",
                   "ddx": "dfdx", "ddy": "dfdy", "dFdx": "dfdx", "dFdy": "dfdy",
                   "inversesqrt": "rsqrt", "mod": "kabeMod", "fmod": "kabeMod", "rcp": "kabeRcp", "mad": "fma",
                   "sampler2D": "KabeSampler2D", "discard": "discard_fragment()",
                   "M_PI": "3.14159265359f", "M_PI_HALF": "1.57079632679f", "M_PI_2": "6.28318530718f",
                   "SQRT_2": "1.41421356237f", "SQRT_3": "1.73205080756f"]
        for type in UniformType.allCases { map[type.rawValue] = type.msl }
        for n in 2...4 { map["CAST\(n)"] = "float\(n)"; map["CAST\(n)X\(n)"] = "float\(n)x\(n)" }
        return map
    }()
    static func id(_ t: String) -> String {
        (reserved.contains(t) || t.hasPrefix("we_") || t.lowercased().hasPrefix("kabe")) ? "we_" + t : t
    }
    static func spell(_ t: String) -> String { names[t] ?? id(t) }

    static func render(_ tokens: [String], structs: Set<String>, varWidths: [String: Int] = [:], depth: Int = 0) throws -> String {
        guard depth < 128 else { throw shaderError("Expression nesting limit") }
        var result: [String] = [], i = 0
        var widths = varWidths
        let vecWidths: [String: Int] = ["float2": 2, "float3": 3, "float4": 4, "int2": 2, "int3": 3, "int4": 4, "uint2": 2, "uint3": 3, "uint4": 4]
        while i < tokens.count {
            let t = tokens[i]; i += 1
            if ["lowp", "mediump", "highp"].contains(t) { continue }
            let name = spell(t)
            let constructor = constructors.contains(name)
            // Track local vector variable declaration and apply HLSL-style implicit truncation on '=' init
            if let vw = vecWidths[name], i + 1 < tokens.count, ShaderTokens.identifier(tokens[i]), tokens[i + 1] != "(" {
                let varName = tokens[i]
                widths[varName] = vw
                if i + 2 < tokens.count, tokens[i + 1] == "=" {
                    // Find end of initializer expression (top-level ';' or ',')
                    var j = i + 2, pDepth = 0, bDepth = 0
                    while j < tokens.count {
                        let tk = tokens[j]
                        if tk == "(" { pDepth += 1 }
                        else if tk == ")" { pDepth -= 1 }
                        else if tk == "{" { bDepth += 1 }
                        else if tk == "}" { bDepth -= 1 }
                        else if pDepth == 0 && bDepth == 0 && (tk == ";" || tk == ",") { break }
                        j += 1
                    }
                    let exprTokens = Array(tokens[(i + 2)..<j])
                    if !exprTokens.isEmpty && exprTokens.first != "{" {
                        let renderedExpr = try render(exprTokens, structs: structs, varWidths: widths, depth: depth + 1)
                        result.append(name)
                        result.append(id(varName))
                        result.append("=")
                        result.append("kabe_\(name)(\(renderedExpr))")
                        i = j
                        continue
                    }
                }
            }
            // HLSL implicit truncation: wideVecVar (-|+|*|/) CAST2/vec2(...) -> wideVecVar.xy op ...
            if let lw = widths[t], i + 2 < tokens.count, ["+", "-", "*", "/"].contains(tokens[i]) {
                let rhsName = spell(tokens[i + 1])
                if let rw = vecWidths[rhsName], rw < lw, tokens[i + 2] == "(" {
                    let swizzle = rw == 2 ? ".xy" : ".xyz"
                    result.append(name + swizzle)
                    continue
                }
            }
            if i < tokens.count, tokens[i] == "(",
               constructor || structs.contains(t) || ["mul", "saturate", "atan", "clip", "texSample2D", "texSample2DLod", "texSample2DBias", "texSample2DGrad", "texture2D"].contains(t) {
                let (raw, end) = try ShaderTokens.arguments(tokens, open: i)
                let a = try raw.map { try render($0, structs: structs, varWidths: widths, depth: depth + 1) }
                i = end
                switch t {
                case "mul" where a.count == 2: result.append("kabeMul((\(a[0])), (\(a[1])))")
                case "saturate" where a.count == 1: result.append("clamp(\(a[0]), 0.0f, 1.0f)")
                case "atan" where a.count == 1: result.append("atan(\(a[0]))")
                case "atan" where a.count == 2: result.append("atan2(\(a[0]), \(a[1]))")
                case "clip" where a.count == 1: result.append("kabeClip(\(a[0]))")
                case "texSample2DGrad" where a.count == 4:
                    result.append("(\(a[0])).tex.sample((\(a[0])).smp, \(a[1]), gradient2d(\(a[2]), \(a[3])))")
                case "texture2D", "texSample2D", "texSample2DLod", "texSample2DBias":
                    let plain = t == "texture2D" || t == "texSample2D"
                    if !plain, a.count == 2 {
                        result.append("kabeSamplePacked\(t == "texSample2DLod" ? "Lod" : "Bias")(\(a[0]), \(a[1]))")
                    } else {
                        guard a.count == (plain ? 2 : 3) else { throw shaderError("Invalid arguments to \(t)") }
                        let lod = plain ? "" : ", \(t == "texSample2DLod" ? "level" : "bias")(\(a[2]))"
                        result.append("(\(a[0])).tex.sample((\(a[0])).smp, \(a[1])\(lod))")
                    }
                default:
                    let args = a.joined(separator: ", ")
                    if constructor { result.append("kabe_\(name)(\(args))") }
                    else if structs.contains(t) { result.append("\(name){\(args)}") }
                    else { throw shaderError("Invalid arguments to \(t)") }
                }
            } else { result.append(name) }
        }
        return result.joined(separator: " ")
    }

    static func function(_ tokens: [String], structs: Set<String>, varWidths: [String: Int] = [:]) throws -> String {
        guard let i = tokens.firstIndex(of: "(") else { throw shaderError("Invalid function") }
        let (args, end) = try ShaderTokens.arguments(tokens, open: i)
        var templateParams: [String] = []
        let params = try args.filter { $0 != ["void"] }.map { a in
            let ref = a.contains("out") || a.contains("inout")
            var parts = a.filter { !["out", "inout", "in", "lowp", "highp", "mediump"].contains($0) }
            if let array = parts.firstIndex(of: "[") {
                guard array >= 2 else { throw shaderError("Invalid array parameter") }
                let name = parts[array - 1]
                if !ref {
                    // Use a member template so both `constant float*` (e.g. g_AudioSpectrum16Left)
                    // and local `thread float[N]` arrays bind without address-space mismatch.
                    let tp = "KabeArr\(templateParams.count)"
                    templateParams.append("typename \(tp)")
                    return "\(tp) \(id(name))"
                }
                parts.replaceSubrange((array - 1)..<array, with: ["(", "&", name, ")"])
                return "thread " + (try render(parts, structs: structs))
            } else if ref {
                guard parts.count >= 2 else { throw shaderError("Invalid out parameter") }
                parts.insert("&", at: parts.count - 1)
            }
            return (ref ? "thread " : "") + (try render(parts, structs: structs))
        }
        let templatePrefix = templateParams.isEmpty ? "" : "template<\(templateParams.joined(separator: ", "))> "
        return try templatePrefix + render(Array(tokens[..<i]), structs: structs) + "(" + params.joined(separator: ", ") + ") " +
            render(Array(tokens[end...]), structs: structs, varWidths: varWidths)
    }

    private static let constructors = Set(UniformType.allCases.filter { $0.lanes > 1 }.map(\.msl))

    static let preamble: String = {
        var s = """
        #include <metal_stdlib>
        using namespace metal;
        struct KabeSampler2D { texture2d<float> tex; sampler smp; };
        inline float4 kabeSamplePackedLod(KabeSampler2D t, float4 p) { return t.tex.sample(t.smp, p.xy, level(p.w)); }
        inline float4 kabeSamplePackedBias(KabeSampler2D t, float4 p) { return t.tex.sample(t.smp, p.xy, bias(p.w)); }
        template<typename T, typename U> inline T kabeMod(T x, U y) { return x - y * floor(x / y); }
        template<typename T> inline T kabeRcp(T x) { return T(1.0f) / x; }
        inline void kabeClip(float x) { if (x < 0.0f) discard_fragment(); }
        template<typename T, int N> inline void kabeClip(vec<T, N> x) { if (any(x < T(0))) discard_fragment(); }
        template<typename A, typename B> inline auto kabeMul(A a, B b) -> decltype(b * a) { return b * a; }
        inline float4 kabeMul(float4 v, float4x4 m) { return m * v; }
        inline float3 kabeMul(float3 v, float3x3 m) { return m * v; }
        inline float2 kabeMul(float2 v, float2x2 m) { return m * v; }
        inline float4 kabeMul(float4x4 m, float4 v) { return v * m; }
        inline float3 kabeMul(float3x3 m, float3 v) { return v * m; }
        inline float2 kabeMul(float2x2 m, float2 v) { return v * m; }
        inline float4x4 kabeMul(float4x4 a, float4x4 b) { return b * a; }
        inline float3x3 kabeMul(float3x3 a, float3x3 b) { return b * a; }
        inline float2x2 kabeMul(float2x2 a, float2x2 b) { return b * a; }
        inline float2x2 inverse(float2x2 m) {
            float det = m[0][0] * m[1][1] - m[1][0] * m[0][1];
            float inv = abs(det) > 1e-8f ? 1.0f / det : 0.0f;
            return float2x2(float2(m[1][1], -m[0][1]) * inv, float2(-m[1][0], m[0][0]) * inv);
        }
        inline float3x3 inverse(float3x3 m) {
            float3 c0 = cross(m[1], m[2]);
            float3 c1 = cross(m[2], m[0]);
            float3 c2 = cross(m[0], m[1]);
            float det = dot(m[0], c0);
            float inv = abs(det) > 1e-8f ? 1.0f / det : 0.0f;
            return transpose(float3x3(c0 * inv, c1 * inv, c2 * inv));
        }
        template<typename T> struct KabeWidth { enum { value = 1 }; };
        template<typename T,int N> struct KabeWidth<vec<T,N>> { enum { value = N }; };
        template<typename... A> struct KabeTotal;
        template<> struct KabeTotal<> { enum { value = 0 }; };
        template<typename T,typename... A> struct KabeTotal<T,A...> { enum { value = KabeWidth<T>::value + KabeTotal<A...>::value }; };
        template<typename T> constexpr uint kabeLanes(T x) { return 1; }
        template<typename T,int N> constexpr uint kabeLanes(vec<T,N> x) { return N; }
        template<typename T> constexpr T kabeLane(T x, uint i) { return x; }
        template<typename T,int N> constexpr T kabeLane(vec<T,N> x, uint i) { return x[i]; }
        template<typename D,typename T> constexpr D kabeGet(uint i,T x) { return D(kabeLane(x,i)); }
        template<typename D,typename T,typename... Rest> constexpr D kabeGet(uint i,T x,Rest... rest) {
            return i<kabeLanes(x) ? D(kabeLane(x,i)) : kabeGet<D>(i-kabeLanes(x),rest...);
        }
        """
        // GLSL constructors consume a stream of components; Metal rejects e.g.
        // float2(float4) and float3(float2,float2). Evaluate arguments only once.
        for type in UniformType.allCases where type.lanes > 1 && !type.matrix {
            let components = (0..<type.lanes).map { "kabeGet<\(type.scalar)>(\($0),a...)" }.joined(separator: ",")
            s += "\ntemplate<typename... A> constexpr \(type.msl) kabe_\(type.msl)(A... a) { static_assert(KabeTotal<A...>::value >= \(type.lanes) || KabeTotal<A...>::value == 1, \"vector width\"); return \(type.msl)(\(components)); }"
        }
        // HLSL-compatible vector truncation & scalar broadcast for mix/lerp, min, max, step.
        s += """
        \ntemplate<int N> struct KabeCast;
        template<> struct KabeCast<1> { template<typename T> static inline float apply(T x) { return kabeGet<float>(0, x); } };
        template<> struct KabeCast<2> { template<typename T> static inline float2 apply(T x) { return kabe_float2(x); } };
        template<> struct KabeCast<3> { template<typename T> static inline float3 apply(T x) { return kabe_float3(x); } };
        template<> struct KabeCast<4> { template<typename T> static inline float4 apply(T x) { return kabe_float4(x); } };
        template<int A, int B> struct KabeTargetWidth { enum { value = (A == 1) ? B : ((B == 1) ? A : (A < B ? A : B)) }; };
        template<typename T> inline T kabeMin(T a, T b) { return metal::min(a, b); }
        template<typename A, typename B>
        inline auto kabeMin(A a, B b) -> decltype(metal::min(KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(a), KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(b))) {
            constexpr int N = KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value;
            return metal::min(KabeCast<N>::apply(a), KabeCast<N>::apply(b));
        }
        template<typename T> inline T kabeMax(T a, T b) { return metal::max(a, b); }
        template<typename A, typename B>
        inline auto kabeMax(A a, B b) -> decltype(metal::max(KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(a), KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(b))) {
            constexpr int N = KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value;
            return metal::max(KabeCast<N>::apply(a), KabeCast<N>::apply(b));
        }
        template<typename T> inline T kabeStep(T e, T x) { return metal::step(e, x); }
        template<typename A, typename B>
        inline auto kabeStep(A e, B x) -> decltype(metal::step(KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(e), KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(x))) {
            constexpr int N = KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value;
            return metal::step(KabeCast<N>::apply(e), KabeCast<N>::apply(x));
        }
        template<typename T> inline T kabeMix(T a, T b, T t) { return metal::mix(a, b, t); }
        template<typename A, typename B, typename U>
        inline auto kabeMix(A a, B b, U t) -> decltype(metal::mix(KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(a), KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(b), KabeCast<KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value>::apply(t))) {
            constexpr int N = KabeTargetWidth<KabeWidth<A>::value, KabeWidth<B>::value>::value;
            return metal::mix(KabeCast<N>::apply(a), KabeCast<N>::apply(b), KabeCast<N>::apply(t));
        }
        """
        // GLSL matrix resize keeps the overlapping square and extends with identity.
        for n in 2...4 {
            let to = "float\(n)x\(n)"
            s += "\ntemplate<typename T> inline \(to) kabe_\(to)(T x) { return \(to)(x); }"
            let values = (0..<(n*n)).map { "kabeGet<float>(\($0),x,y,a...)" }.joined(separator: ",")
            s += "\ntemplate<typename T,typename U,typename... A> inline \(to) kabe_\(to)(T x,U y,A... a) { static_assert(KabeTotal<T,U,A...>::value >= \(n*n), \"matrix width\"); return \(to)(\(values)); }"
            if n == 2 { s += "\ntemplate<typename T> inline \(to) kabe_\(to)(vec<T,4> x) { return \(to)(float2(x.xy),float2(x.zw)); }" }
            for m in 2...4 where m != n {
                let cols = (0..<n).map { c in
                    "float\(n)(" + (0..<n).map { r in c < m && r < m ? "x[\(c)][\(r)]" : c == r ? "1." : "0." }.joined(separator: ",") + ")"
                }
                s += "\ninline \(to) kabe_\(to)(float\(m)x\(m) x) { return \(to)(\(cols.joined(separator: ","))); }"
            }
        }
        return s
    }()
}
