import Foundation
import KabeCore

public struct BinaryReader: Sendable {
    private let data: Data
    public private(set) var offset = 0
    public var remaining: Int { data.count - offset }

    public init(_ data: Data) { self.data = data }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= remaining else {
            throw KabeError.corruptedData("Expected \(count) bytes at offset \(offset), have \(remaining)")
        }
        offset += count
    }

    private mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let start = offset
        try skip(MemoryLayout<T>.size)
        return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: start, as: T.self)) }
    }

    public mutating func readUInt8() throws -> UInt8 { try integer(UInt8.self) }
    public mutating func readUInt16() throws -> UInt16 { try integer(UInt16.self) }
    public mutating func readUInt32() throws -> UInt32 { try integer(UInt32.self) }
    public mutating func readUInt64() throws -> UInt64 { try integer(UInt64.self) }
    public mutating func readInt32() throws -> Int32 { try integer(Int32.self) }
    public mutating func readFloat() throws -> Float { Float(bitPattern: try readUInt32()) }

    public mutating func readBytes(_ count: Int) throws -> Data {
        let start = data.startIndex + offset
        try skip(count)
        return Data(data[start..<start + count])
    }

    mutating func subsection(_ count: Int) throws -> BinaryReader {
        let start = data.startIndex + offset
        try skip(count)
        return BinaryReader(data[start..<start + count])
    }

    func peekWord() -> UInt32? {
        var copy = self
        return try? copy.readUInt32()
    }

    public mutating func readNullTerminatedString(maxLength: Int = 1 << 20) throws -> String {
        let start = data.startIndex + offset
        guard maxLength >= 0, remaining > 0,
              let end = data[start...start + min(remaining - 1, maxLength)].firstIndex(of: 0),
              let value = String(data: data[start..<end], encoding: .utf8) else {
            throw KabeError.invalidFormat("Invalid or unterminated string at \(offset)")
        }
        offset += end - start + 1
        return value
    }

    public mutating func readLengthPrefixedString() throws -> String {
        let length = Int(try readUInt32())
        guard let value = String(data: try readBytes(length), encoding: .utf8) else {
            throw KabeError.invalidFormat("Invalid UTF-8")
        }
        return value
    }

    mutating func count(_ name: String, _ range: ClosedRange<Int> = 0...Int(Int32.max)) throws -> Int {
        let value = Int(try readInt32())
        guard range.contains(value) else { throw KabeError.invalidFormat("Invalid \(name): \(value)") }
        return value
    }

    mutating func version(_ prefix: String, _ range: ClosedRange<Int>) throws -> Int {
        let tag = try readNullTerminatedString(maxLength: 8)
        guard tag.utf8.count == 8, tag.hasPrefix(prefix), tag.utf8.suffix(4).allSatisfy({ (48...57).contains($0) }),
              let value = Int(tag.suffix(4)), range.contains(value) else {
            throw KabeError.unsupportedVersion("Expected \(prefix) \(range), found \(tag)")
        }
        return value
    }

    mutating func finite() throws -> Float {
        let f = try readFloat()
        guard f.isFinite else { throw KabeError.invalidFormat("Non-finite float at \(offset - 4)") }
        return f
    }
}

struct BinaryWriter {
    var data = Data()

    mutating func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    mutating func number(_ value: Int) throws {
        guard let i = Int32(exactly: value) else { throw KabeError.invalidFormat("Count exceeds Int32") }
        put(i)
    }
    mutating func float(_ value: Float) { put(value.bitPattern) }
    mutating func string(_ value: String) throws {
        guard !value.utf8.contains(0) else { throw KabeError.invalidFormat("NUL in string") }
        data.append(contentsOf: value.utf8)
        data.append(0)
    }
    mutating func tag(_ prefix: String, _ version: Int) throws {
        try string(String(format: "%@%04d", prefix, version))
    }
}
