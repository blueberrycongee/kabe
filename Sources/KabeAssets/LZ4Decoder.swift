import Compression
import Foundation
import KabeCore

public enum LZ4Decoder: Sendable {
    static let byteLimit = 512 << 20

    public static func decompress(_ block: Data, decompressedSize: Int) throws -> Data {
        try decode(block, size: decompressedSize, native: true)
    }

    static func decode(_ block: Data, size: Int, native: Bool) throws -> Data {
        guard (0...byteLimit).contains(size) else { throw KabeError.resourceLimitExceeded("LZ4 output size") }
        return try block.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            // The buffer API can report success when it only filled a prefix of the output.
            // Walk sequence headers (not literal data) before allocating or accepting native output.
            try walk(src, size: size) { _, _, _, _, _ in }
            if size == 0 { return Data() }
            var result = Data(count: size)
            try result.withUnsafeMutableBytes { rawOut in
                let out = rawOut.bindMemory(to: UInt8.self)
                if native, compression_decode_buffer(out.baseAddress!, size, src.baseAddress!, src.count,
                                                     nil, COMPRESSION_LZ4_RAW) == size { return }
                try walk(src, size: size) { source, dest, literals, distance, match in
                    out.baseAddress!.advanced(by: dest).update(from: src.baseAddress! + source, count: literals)
                    let start = dest + literals
                    // LZ4 matches can overlap; a repeated byte can describe a whole mip.
                    for j in 0..<match { out[start + j] = out[start + j - distance] }
                }
            }
            return result
        }
    }

    private static func walk(
        _ src: UnsafeBufferPointer<UInt8>, size: Int,
        sequence: (Int, Int, Int, Int, Int) -> Void
    ) throws {
        var cursor = 0, written = 0
        let invalid = KabeError.decompressionFailed("Invalid raw LZ4 sequence or output length")
        func length(_ nibble: Int) throws -> Int {
            var n = nibble
            if n == 15 {
                while true {
                    guard cursor < src.count else { throw invalid }
                    let extra = Int(src[cursor])
                    cursor += 1
                    n += extra
                    guard n <= size else { throw invalid }
                    if extra != 255 { break }
                }
            }
            return n
        }
        while cursor < src.count {
            let token = src[cursor]
            cursor += 1
            let literals = try length(Int(token >> 4)), source = cursor
            guard literals <= src.count - cursor, literals <= size - written else { throw invalid }
            cursor += literals
            let start = written + literals
            if cursor == src.count {
                guard start == size else { throw invalid }
                sequence(source, written, literals, 0, 0)
                return
            }
            guard src.count - cursor >= 2 else { throw invalid }
            let distance = Int(src[cursor]) | Int(src[cursor + 1]) << 8
            cursor += 2
            let match = try length(Int(token & 15)) + 4
            guard distance > 0, distance <= start, match <= size - start else { throw invalid }
            sequence(source, written, literals, distance, match)
            written = start + match
        }
        throw invalid
    }

    /// Fixture encoder. Incompressible input can always be represented by a single literal run.
    public static func compress(_ bytes: Data) throws -> Data {
        guard bytes.count <= byteLimit else { throw KabeError.resourceLimitExceeded("LZ4 input size") }
        if bytes.isEmpty { return Data([0]) }
        var out = Data(count: bytes.count + bytes.count / 255 + 16)
        let n = bytes.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW)
            }
        }
        if n > 0 { out.count = n; return out }
        var literal = Data([UInt8(min(bytes.count, 15) << 4)])
        if bytes.count >= 15 {
            let extra = bytes.count - 15
            literal.append(Data(repeating: 255, count: extra / 255))
            literal.append(UInt8(extra % 255))
        }
        literal.append(bytes)
        return literal
    }
}
