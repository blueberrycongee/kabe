import Foundation

public enum KabeError: Error, Sendable, LocalizedError, Equatable {
    case fileNotFound(String)
    case invalidFormat(String)
    case unsupportedVersion(String)
    case corruptedData(String)
    case decompressionFailed(String)
    case shaderCompilationFailed(String)
    case scriptExecutionFailed(String)
    case metalUnavailable
    case resourceLimitExceeded(String)
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let msg): return "File not found: \(msg)"
        case .invalidFormat(let msg): return "Invalid format: \(msg)"
        case .unsupportedVersion(let msg): return "Unsupported version: \(msg)"
        case .corruptedData(let msg): return "Corrupted data: \(msg)"
        case .decompressionFailed(let msg): return "Decompression failed: \(msg)"
        case .shaderCompilationFailed(let msg): return "Shader compilation failed: \(msg)"
        case .scriptExecutionFailed(let msg): return "Script execution failed: \(msg)"
        case .metalUnavailable: return "Metal graphics device is unavailable"
        case .resourceLimitExceeded(let msg): return "Resource limit exceeded: \(msg)"
        case .ioError(let msg): return "I/O error: \(msg)"
        }
    }
}
