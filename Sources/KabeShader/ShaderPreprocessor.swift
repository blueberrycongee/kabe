import Foundation
import KabeCore

public enum ShaderValue: Decodable, Equatable, Sendable {
    case number(Double), bool(Bool), string(String), array([Self]), object([String: Self]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([Self].self) { self = .array(a) }
        else { self = .object(try c.decode([String: Self].self)) }
    }

    var string: String? { if case let .string(s) = self { s } else { nil } }
    var integer: Int? {
        switch self {
        case .number(let n): Int(exactly: n)
        case .bool(let b): b ? 1 : 0
        case .string(let s): Int(s)
        default: nil
        }
    }
}

public struct ShaderCombo: Equatable, Sendable {
    public let name: String
    public let type: String
    public let defaultValue: Int
    public let value: Int
    public let metadata: [String: ShaderValue]
}

public struct PreprocessedShader: Sendable {
    public let source: String
    public let combos: [String: ShaderCombo]
    public let materials: [String: [String: ShaderValue]]
    public let requirements: [[String: ShaderValue]]
}

public struct ShaderPreprocessor: Sendable {
    public let vfs: any VirtualFileSystem

    public init(vfs: any VirtualFileSystem) { self.vfs = vfs }

    public func preprocess(path: String, combos: [String: Int] = [:]) throws -> PreprocessedShader {
        try preprocess(source: vfs.readString(path), path: path, combos: combos)
    }

    public func preprocess(source: String, path: String = "shaders/input", combos: [String: Int] = [:]) throws -> PreprocessedShader {
        var macros = combos.mapValues { Macro([String($0)]) }
        macros["HLSL"] = Macro(["1"])
        macros["HLSL_SM40"] = Macro(["1"])
        var state = Preprocessing(vfs: vfs, overrides: combos, macros: macros)
        try state.process(source, VFSPath.normalize(path), stack: [])
        return PreprocessedShader(source: state.output.joined(separator: "\n"), combos: state.combos,
                                  materials: state.materials, requirements: state.requirements)
    }

    /// Scans raw shader lines (including inside `#if` blocks) for `uniform sampler2D g_TextureN; // { ... }`
    /// annotations to discover texture-bound combo toggles (`"combo":"MASK"`) and default textures (`"default":"util/noflow"`).
    public static func scanTextureMetadata(source: String) -> (combos: [Int: String], defaults: [Int: String]) {
        var combos: [Int: String] = [:]
        var defaults: [Int: String] = [:]
        let decoder = JSONDecoder()
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            guard rawLine.contains("g_Texture"), rawLine.contains("sampler2D"),
                  let commentRange = rawLine.range(of: "//"),
                  let braceIdx = rawLine[commentRange.upperBound...].firstIndex(of: "{")
            else { continue }
            let code = rawLine[..<commentRange.lowerBound]
            guard let texRange = code.range(of: "g_Texture") else { continue }
            let digits = code[texRange.upperBound...].prefix(while: \.isNumber)
            guard let slot = Int(digits), (0..<16).contains(slot) else { continue }
            let jsonSlice = rawLine[braceIdx...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let meta = try? decoder.decode([String: ShaderValue].self, from: Data(jsonSlice.utf8)) else { continue }
            if let combo = meta["combo"]?.string, !combo.isEmpty {
                combos[slot] = combo
            }
            if let def = meta["default"]?.string, !def.isEmpty {
                defaults[slot] = def
            }
        }
        return (combos, defaults)
    }
}

private struct Branch {
    var active: Bool
    var taken: Bool
    var hadElse = false
}

private struct Preprocessing {
    let vfs: any VirtualFileSystem
    let overrides: [String: Int]
    var macros: [String: Macro]
    var combos: [String: ShaderCombo] = [:]
    var materials: [String: [String: ShaderValue]] = [:]
    var requirements: [[String: ShaderValue]] = []
    var output: [String] = []
    var once: Set<String> = []
    var bytesLeft = 16 << 20
    var tokensLeft = 2_000_000
    var outputBytesLeft = 32 << 20

    mutating func process(_ text: String, _ path: String, stack: [String]) throws {
        let key = path.lowercased()
        if once.contains(key) { return }
        // Re-enter once so conventional #ifndef guards can suppress mutual
        // includes. A second active recurrence is an unguarded cycle.
        guard stack.count < 64, stack.filter({ $0 == key }).count < 2 else {
            throw shaderError("Recursive include: \((stack + [key]).joined(separator: " -> "))")
        }
        bytesLeft -= text.utf8.count
        guard bytesLeft >= 0 else { throw shaderError("Shader input limit at \(path)") }
        var branches: [Branch] = [], pending: [ExpansionToken] = [], blockComment = false
        var nextMaterial: [String: ShaderValue]?
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let spliced = cleaned.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\\\n", with: "")
        for (index, line) in spliced.components(separatedBy: "\n").enumerated() {
            let (code, comment) = Self.splitComments(line, block: &blockComment)
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            let spelled = ShaderTokens.spelled(trimmed), tokens = spelled.map(\.text)
            let active = branches.last?.active ?? true
            do {
                if tokens.first != "#" {
                    guard active else { continue }
                    if let comment {
                        let meta = comment.trimmingCharacters(in: .whitespaces)
                        if meta.hasPrefix("[") || (tokens.contains("uniform") && meta.hasPrefix("{")) {
                            try flush(&pending)
                            try metadata(meta, next: &nextMaterial)
                        }
                    }
                    if let meta = nextMaterial, let i = tokens.firstIndex(of: "uniform"), i + 2 < tokens.count {
                        materials[tokens[i + 2]] = meta; nextMaterial = nil
                    }
                    pending += spelled
                    continue
                }
                try flush(&pending)
                let op = tokens.dropFirst().first ?? ""
                let args = Array(tokens.dropFirst(2)), name = args.first ?? ""
                switch op {
                case "if", "ifdef", "ifndef":
                    var yes = false
                    if active {
                        if op == "if" { yes = try condition(args) }
                        else {
                            guard args.count == 1, ShaderTokens.identifier(name) else { throw shaderError("Expected macro after #\(op)") }
                            yes = (macros[name] != nil) == (op == "ifdef")
                        }
                    }
                    branches.append(Branch(active: yes, taken: yes))
                case "else", "elif":
                    guard var last = branches.popLast(), !last.hadElse else { throw shaderError("Unexpected #\(op)") }
                    var yes = !last.taken && (branches.last?.active ?? true)
                    if yes, op == "elif" { yes = try condition(args) }
                    last.active = yes; last.taken = last.taken || yes; last.hadElse = op == "else"
                    branches.append(last)
                case "endif":
                    guard branches.popLast() != nil else { throw shaderError("Unexpected #endif") }
                default:
                    guard active else { continue }
                    switch op {
                    case "define":
                        guard ShaderTokens.identifier(name) else { throw shaderError("Expected macro name") }
                        let definition = trimmed.dropFirst().drop(while: \.isWhitespace).dropFirst(op.count).drop(while: \.isWhitespace)
                        if definition.dropFirst(name.count).first == "(" {
                            let (params, end) = try ShaderTokens.arguments(args, open: 1)
                            var names = params.compactMap { $0.count == 1 ? $0.first : nil }
                            let variadic = names.last == "..."
                            if variadic { names[names.count - 1] = "__VA_ARGS__" }
                            guard names.count == params.count, Set(names).count == names.count,
                                  names.allSatisfy(ShaderTokens.identifier) else { throw shaderError("Invalid parameters of \(name)") }
                            macros[name] = Macro(spelling: Array(spelled.dropFirst(2 + end)), parameters: names, variadic: variadic)
                        } else { macros[name] = Macro(spelling: Array(spelled.dropFirst(3))) }
                    case "undef":
                        guard args.count == 1, ShaderTokens.identifier(name) else { throw shaderError("Expected macro after #undef") }
                        macros.removeValue(forKey: name)
                    case "include":
                        var expander = MacroExpander(macros)
                        let target = try expander.expand(spelling: Array(spelled.dropFirst(2)))
                        guard target.count == 1, let quoted = target.first, quoted.first == "\"", quoted.last == "\"" else {
                            throw shaderError("Expected quoted include")
                        }
                        let file = String(quoted.dropFirst().dropLast())
                        let dir = path.split(separator: "/").dropLast().joined(separator: "/")
                        let paths = file.lowercased().hasPrefix("shaders/") ? [file, "\(dir)/\(file)"] : ["\(dir)/\(file)", "shaders/\(file)", file]
                        let candidates = paths.map(VFSPath.normalize)
                        let found = candidates.first(where: vfs.exists)
                            ?? vfs.resolveWorkshopAsset(file.lowercased().hasPrefix("shaders/") ? file : "shaders/\(file)")
                        guard let found else { throw KabeError.fileNotFound(file) }
                        try process(vfs.readString(found), found, stack: stack + [key])
                    case "pragma" where name == "once": once.insert(key)
                    case "version", "precision", "extension", "pragma", "line", "": break
                    default: throw shaderError("#\(op) \(args.joined(separator: " "))")
                    }
                }
            } catch { throw shaderError("\(path):\(index + 1): \(error.localizedDescription)") }
        }
        guard branches.isEmpty, !blockComment else { throw shaderError("\(path): unclosed conditional or comment") }
        try flush(&pending)
    }

    mutating func flush(_ pending: inout [ExpansionToken]) throws {
        guard !pending.isEmpty else { return }
        var expander = MacroExpander(macros)
        let expanded = try expander.expand(spelling: pending)
        tokensLeft -= expanded.count
        for t in expanded {
            outputBytesLeft -= 1 + t.utf8.count
            guard outputBytesLeft >= 0 else { throw shaderError("Shader output byte limit") }
        }
        guard tokensLeft >= 0 else { throw shaderError("Shader output token limit") }
        output.append(expanded.joined(separator: " ")); pending.removeAll(keepingCapacity: true)
    }

    func condition(_ args: [String]) throws -> Bool {
        var expression = try IntegerExpression(args, macros: macros)
        return try expression.evaluate() != 0
    }

    mutating func metadata(_ comment: String, next: inout [String: ShaderValue]?) throws {
        let tag = comment.prefix(while: { $0 != "{" }).trimmingCharacters(in: .whitespaces)
        guard ["[COMBO]", "[MATERIAL]", "[REQUIRE]", ""].contains(tag), let brace = comment.firstIndex(of: "{") else { return }
        let meta = try JSONDecoder().decode([String: ShaderValue].self, from: Data(comment[brace...].utf8))
        switch tag {
        case "[COMBO]":
            guard let name = (meta["combo"] ?? meta["name"])?.string else { throw shaderError("Missing combo name") }
            let d = meta["default"]?.integer ?? 0, value = overrides[name] ?? d
            combos[name] = ShaderCombo(name: name, type: meta["type"]?.string ?? "int", defaultValue: d, value: value, metadata: meta)
            macros[name] = Macro([String(value)])
        case "[REQUIRE]": requirements.append(meta)
        default:
            if let key = (meta["uniform"] ?? meta["name"])?.string { materials[key] = meta }
            else {
                if let key = meta["material"]?.string { materials[key] = meta }
                next = meta
            }
        }
    }

    static func splitComments(_ line: String, block: inout Bool) -> (String, String?) {
        var s = line[...], code = "", quoted = false
        while !s.isEmpty {
            if block {
                guard let end = s.range(of: "*/") else { break }
                block = false; s = s[end.upperBound...]
            } else if !quoted && s.hasPrefix("//") { return (code, String(s.dropFirst(2))) }
            else if !quoted && s.hasPrefix("/*") { code.append(" "); block = true; s = s.dropFirst(2) }
            else {
                let c = s.removeFirst()
                code.append(c)
                if quoted, c == "\\", !s.isEmpty { code.append(s.removeFirst()) }
                else if c == "\"" { quoted.toggle() }
            }
        }
        return (code, nil)
    }
}
