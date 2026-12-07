import Foundation

public let kabeCLIVersion = "0.1.0"

enum CLIError: Error, LocalizedError {
    case invalidArguments(String)
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg): return msg
        case .executionFailed(let msg): return msg
        }
    }
}

struct ParsedOptions: Sendable {
    var json = false
    var help = false
    var dumpMSL = false
    var positionals: [String] = []
    var values: [String: [String]] = [:]

    func single(_ key: String) -> String? {
        values[key]?.last
    }

    func all(_ key: String) -> [String] {
        values[key] ?? []
    }

    func intValue(_ key: String) throws -> Int? {
        guard let raw = single(key) else { return nil }
        guard let parsed = Int(raw) else {
            throw CLIError.invalidArguments("Expected integer for --\(key), got '\(raw)'")
        }
        return parsed
    }

    func doubleValue(_ key: String) throws -> Double? {
        guard let raw = single(key) else { return nil }
        guard let parsed = Double(raw) else {
            throw CLIError.invalidArguments("Expected number for --\(key), got '\(raw)'")
        }
        return parsed
    }
}

enum CLIParser {
    static func parse(_ args: [String], valueFlags: Set<String> = [], booleanFlags: Set<String> = []) throws -> ParsedOptions {
        var result = ParsedOptions()
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--json" {
                result.json = true
                index += 1
            } else if arg == "--help" || arg == "-h" {
                result.help = true
                index += 1
            } else if arg == "--dump-msl" {
                result.dumpMSL = true
                index += 1
            } else if arg.hasPrefix("--") {
                let rawKey = String(arg.dropFirst(2))
                if let eqIndex = rawKey.firstIndex(of: "=") {
                    let key = String(rawKey[..<eqIndex])
                    let val = String(rawKey[rawKey.index(after: eqIndex)...])
                    guard valueFlags.contains(key) else {
                        throw CLIError.invalidArguments("Unknown option --\(key)")
                    }
                    result.values[key, default: []].append(val)
                    index += 1
                } else if booleanFlags.contains(rawKey) {
                    result.values[rawKey, default: []].append("true")
                    index += 1
                } else if valueFlags.contains(rawKey) {
                    guard index + 1 < args.count else {
                        throw CLIError.invalidArguments("Missing value after --\(rawKey)")
                    }
                    result.values[rawKey, default: []].append(args[index + 1])
                    index += 2
                } else {
                    throw CLIError.invalidArguments("Unknown option --\(rawKey)")
                }
            } else if arg.hasPrefix("-"), arg.count > 1 {
                throw CLIError.invalidArguments("Unknown flag \(arg)")
            } else {
                result.positionals.append(arg)
                index += 1
            }
        }
        return result
    }
}

func emitJSON<T: Encodable>(_ payload: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(payload)
    if let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

func printStderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func formatByteSize(_ bytes: UInt64) -> String {
    let units = ["B", "KB", "MB", "GB"]
    var value = Double(bytes)
    var unitIndex = 0
    while value >= 1024 && unitIndex < units.count - 1 {
        value /= 1024
        unitIndex += 1
    }
    if unitIndex == 0 {
        return "\(bytes) B"
    }
    return String(format: "%.1f %@", value, units[unitIndex])
}

func padRight(_ text: String, to width: Int) -> String {
    if text.count >= width { return text }
    return text + String(repeating: " ", count: width - text.count)
}
