import Foundation
import KabeCore

func shaderError(_ message: String) -> KabeError { .shaderCompilationFailed(message) }

enum ShaderTokens {
    // Keep exponent signs, quoted include paths, and compound operators intact.
    static let pattern = try! NSRegularExpression(pattern: #""(?:\\.|[^"\\])*"|[A-Za-z_]\w*|0[xX][0-9A-Fa-f]+[uUlL]*|(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?[fFuUlL]*|<<=|>>=|\.\.\.|\+\+|--|&&|\|\||==|!=|<=|>=|<<|>>|[+*/%&|^-]=|##|\S"#)

    static func scan(_ text: String) -> [String] {
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    static func spelled(_ text: String) -> [ExpansionToken] {
        let ns = text as NSString
        var end = -1
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            defer { end = NSMaxRange(match.range) }
            return ExpansionToken(text: ns.substring(with: match.range), spaced: end != match.range.location)
        }
    }

    static func identifier(_ s: String) -> Bool {
        guard let c = s.utf8.first else { return false }
        return c == 95 || (65...90).contains(c) || (97...122).contains(c)
    }

    static func arguments(_ tokens: [String], open: Int) throws -> (args: [[String]], end: Int) {
        var args: [[String]] = [], arg: [String] = [], depth = 0
        for i in tokens.indices.dropFirst(open + 1) {
            let t = tokens[i]
            if t == ")" && depth == 0 {
                if !arg.isEmpty || !args.isEmpty { args.append(arg) }
                return (args, i + 1)
            }
            if t == "," && depth == 0 { args.append(arg); arg = []; continue }
            if t == "(" { depth += 1 }
            if t == ")" { depth -= 1 }
            arg.append(t)
        }
        throw shaderError("Unterminated argument list")
    }
}

struct Macro {
    let parameters: [String]?
    let body: [ExpansionToken]
    let variadic: Bool

    init(_ body: [String]) {
        self.init(spelling: body.map { ExpansionToken(text: $0) })
    }

    init(spelling: [ExpansionToken], parameters: [String]? = nil, variadic: Bool = false) {
        self.body = spelling; self.parameters = parameters; self.variadic = variadic
    }
}

struct ExpansionToken {
    let text: String
    var spaced = true
    var disabled: Set<String> = []
}

struct MacroExpander {
    let macros: [String: Macro]
    private var remaining = 1_000_000

    init(_ macros: [String: Macro]) { self.macros = macros }

    mutating func expand(_ tokens: [String]) throws -> [String] {
        try rescan(tokens.map { ExpansionToken(text: $0) }, depth: 0).map(\.text)
    }

    mutating func expand(spelling: [ExpansionToken]) throws -> [String] {
        try rescan(spelling, depth: 0).map(\.text)
    }

    private mutating func rescan(_ input: [ExpansionToken], depth: Int) throws -> [ExpansionToken] {
        guard depth < 128 else { throw shaderError("Macro nesting limit") }
        // A stack allows an object alias expanding to a function name to consume
        // the following argument list from the caller's token stream.
        var stack = Array(input.reversed()), output: [ExpansionToken] = []
        while let token = stack.popLast() {
            remaining -= 1
            guard remaining > 0 else { throw shaderError("Macro expansion limit") }
            let name = token.text
            guard let macro = macros[name], !token.disabled.contains(name) else {
                output.append(token); continue
            }
            var args: [String: [ExpansionToken]] = [:]
            if let params = macro.parameters {
                guard stack.last?.text == "(" else { output.append(token); continue }
                stack.removeLast()
                var actual: [[ExpansionToken]] = [], arg: [ExpansionToken] = [], nesting = 0, closed = false
                while let t = stack.popLast() {
                    if t.text == ")", nesting == 0 {
                        if !arg.isEmpty || !params.isEmpty || !actual.isEmpty { actual.append(arg) }
                        closed = true; break
                    }
                    if t.text == ",", nesting == 0 { actual.append(arg); arg = []; continue }
                    if t.text == "(" { nesting += 1 }
                    if t.text == ")" { nesting -= 1 }
                    arg.append(t)
                }
                if macro.variadic, actual.count >= params.count - 1 {
                    let tail = actual.dropFirst(params.count - 1)
                    actual = Array(actual.prefix(params.count - 1)) + [Array(tail.joined(separator: [ExpansionToken(text: ",", spaced: false)]))]
                }
                guard closed, actual.count == params.count else { throw shaderError("Invalid arguments to \(name)") }
                for (p, a) in zip(params, actual) { args[p] = a }
            }
            let disabled = token.disabled.union([name])
            var expanded = try substitute(macro, args, depth: depth)
            if !expanded.isEmpty { expanded[0].spaced = token.spaced }
            guard expanded.count + stack.count <= remaining else { throw shaderError("Macro expansion limit") }
            for var t in expanded.reversed() where !t.text.isEmpty {
                t.disabled.formUnion(disabled); stack.append(t)
            }
        }
        return output
    }

    private mutating func substitute(_ macro: Macro, _ args: [String: [ExpansionToken]], depth: Int) throws -> [ExpansionToken] {
        var output: [ExpansionToken] = [], cache: [String: [ExpansionToken]] = [:]
        var i = 0, paste = false
        while i < macro.body.count {
            let word = macro.body[i]; i += 1
            if word.text == "##" {
                guard !output.isEmpty, !paste, i < macro.body.count else { throw shaderError("Missing ## operand") }
                paste = true; continue
            }
            var value: [ExpansionToken]
            if word.text == "#", macro.parameters != nil {
                guard i < macro.body.count, let raw = args[macro.body[i].text] else { throw shaderError("# expects a macro parameter") }
                i += 1
                let s = raw.enumerated().map { ($0.offset > 0 && $0.element.spaced ? " " : "") + $0.element.text }.joined()
                let quoted = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                value = [ExpansionToken(text: "\"\(quoted)\"")]
            } else if let raw = args[word.text] {
                if paste || (i < macro.body.count && macro.body[i].text == "##") {
                    value = raw.isEmpty ? [ExpansionToken(text: "")] : raw
                } else if let hit = cache[word.text] { value = hit }
                else {
                    value = try rescan(raw, depth: depth + 1)
                    cache[word.text] = value
                }
            } else { value = [word] }
            if !value.isEmpty { value[0].spaced = word.spaced }
            if paste, let lhs = output.popLast(), let rhs = value.first {
                guard lhs.text.utf8.count + rhs.text.utf8.count <= 1 << 20 else { throw shaderError("Pasted token limit") }
                let text = lhs.text + rhs.text
                guard text.isEmpty || ShaderTokens.scan(text) == [text] else { throw shaderError("Invalid token paste: \(text)") }
                value[0] = ExpansionToken(text: text, spaced: lhs.spaced, disabled: lhs.disabled.intersection(rhs.disabled))
            }
            paste = false
            guard value.count + output.count < remaining else { throw shaderError("Macro expansion limit") }
            output += value
        }
        return output
    }
}

struct IntegerExpression {
    private static let precedence = [
        "||": 1, "&&": 2, "|": 3, "^": 4, "&": 5, "==": 6, "!=": 6,
        "<": 7, "<=": 7, ">": 7, ">=": 7, "<<": 8, ">>": 8,
        "+": 9, "-": 9, "*": 10, "/": 10, "%": 10,
    ]
    private let tokens: [String]
    private var i = 0

    init(_ tokens: [String], macros: [String: Macro]) throws {
        var resolved: [String] = [], cursor = 0
        while cursor < tokens.count {
            let t = tokens[cursor]; cursor += 1
            guard t == "defined" else { resolved.append(t); continue }
            let paren = cursor < tokens.count && tokens[cursor] == "("
            if paren { cursor += 1 }
            guard cursor < tokens.count, ShaderTokens.identifier(tokens[cursor]) else { throw shaderError("Expected macro after defined") }
            resolved.append(macros[tokens[cursor]] == nil ? "0" : "1")
            cursor += 1
            if paren {
                guard cursor < tokens.count, tokens[cursor] == ")" else { throw shaderError("Expected ')' after defined") }
                cursor += 1
            }
        }
        var expander = MacroExpander(macros)
        self.tokens = try expander.expand(resolved)
    }

    mutating func evaluate() throws -> Int {
        let result = try parse(0, true, 0)
        guard i == tokens.count else { throw shaderError("Unexpected #if token: \(tokens[i])") }
        return result
    }

    private mutating func parse(_ min: Int, _ active: Bool, _ depth: Int) throws -> Int {
        guard depth < 256, i < tokens.count else { throw shaderError("Invalid #if operand") }
        let t = tokens[i]; i += 1
        var lhs: Int
        switch t {
        case "(":
            lhs = try parse(0, active, depth + 1)
            guard i < tokens.count, tokens[i] == ")" else { throw shaderError("Unclosed #if group") }
            i += 1
        case "!", "-", "+", "~":
            let v = try parse(11, active, depth + 1)
            lhs = t == "!" ? (v == 0 ? 1 : 0) : t == "-" ? 0 &- v : t == "~" ? ~v : v
        default:
            if ShaderTokens.identifier(t) { lhs = 0 }
            else {
                let s = t.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "ul"))
                let hex = s.hasPrefix("0x")
                guard let n = UInt(hex ? String(s.dropFirst(2)) : s, radix: hex ? 16 : s.hasPrefix("0") ? 8 : 10)
                else { throw shaderError("Invalid integer: \(t)") }
                lhs = Int(bitPattern: n)
            }
        }
        while i < tokens.count, let p = Self.precedence[tokens[i]], p >= min {
            let op = tokens[i]; i += 1
            let rhs = try parse(p + 1, active && !(op == "&&" && lhs == 0 || op == "||" && lhs != 0), depth + 1)
            guard active else { continue }
            switch op {
            case "||": lhs = lhs != 0 || rhs != 0 ? 1 : 0
            case "&&": lhs = lhs != 0 && rhs != 0 ? 1 : 0
            case "==": lhs = lhs == rhs ? 1 : 0
            case "!=": lhs = lhs != rhs ? 1 : 0
            case "<": lhs = lhs < rhs ? 1 : 0
            case "<=": lhs = lhs <= rhs ? 1 : 0
            case ">": lhs = lhs > rhs ? 1 : 0
            case ">=": lhs = lhs >= rhs ? 1 : 0
            case "+": lhs = lhs &+ rhs
            case "-": lhs = lhs &- rhs
            case "*": lhs = lhs &* rhs
            case "/", "%":
                guard rhs != 0 else { throw shaderError("Division by zero in #if") }
                lhs = op == "/" ? lhs.dividedReportingOverflow(by: rhs).partialValue : lhs.remainderReportingOverflow(dividingBy: rhs).partialValue
            case "<<": lhs = lhs << rhs
            case ">>": lhs = lhs >> rhs
            case "&": lhs &= rhs
            case "|": lhs |= rhs
            default: lhs ^= rhs
            }
        }
        if min == 0, i < tokens.count, tokens[i] == "?" {
            i += 1
            let yes = try parse(0, active && lhs != 0, depth + 1)
            guard i < tokens.count, tokens[i] == ":" else { throw shaderError("Expected ':' in #if") }
            i += 1
            let no = try parse(0, active && lhs == 0, depth + 1)
            return lhs != 0 ? yes : no
        }
        return lhs
    }
}
