import Foundation
import XCTest
@testable import KabeAssets

final class BinaryAssetTests: XCTestCase {
    func testLittleEndianUnalignedAndSlicedInput() throws {
        var r = BinaryReader(Data([0, 0xab, 0x12, 0x34, 0x78, 0x56, 0x34, 0x12,
                                   8, 7, 6, 5, 4, 3, 2, 1, 0xff, 0xff, 0xff, 0xff, 0, 0, 0x80, 0x3f,
                                   0x68, 0xc3, 0xa9, 0, 1, 0, 0, 0, 0x62, 9, 7]).dropFirst())
        XCTAssertEqual(try r.readUInt8(), 0xab)
        XCTAssertEqual(try r.readUInt16(), 0x3412)
        XCTAssertEqual(try r.readUInt32(), 0x12345678)
        XCTAssertEqual(try r.readUInt64(), 0x0102030405060708)
        XCTAssertEqual(try r.readInt32(), -1)
        XCTAssertEqual(try r.readFloat(), 1)
        XCTAssertEqual(try r.readNullTerminatedString(), "h\u{e9}")
        XCTAssertEqual(try r.readLengthPrefixedString(), "b")
        XCTAssertEqual(try r.readBytes(2), Data([9, 7]))
        XCTAssertEqual(r.remaining, 0)
        XCTAssertThrowsError(try r.readUInt8())
    }

    func testInvalidLengthsStringsAndScalarTruncation() {
        var r = BinaryReader(Data([255, 255, 255, 255, 65, 65, 65]))
        XCTAssertThrowsError(try r.readUInt64())
        XCTAssertThrowsError(try r.readBytes(-1))
        XCTAssertThrowsError(try r.readBytes(Int.max))
        XCTAssertThrowsError(try r.readNullTerminatedString())
        XCTAssertThrowsError(try r.readLengthPrefixedString())
        var utf8 = BinaryReader(Data([255, 0]))
        XCTAssertThrowsError(try utf8.readNullTerminatedString())
        var limit = BinaryReader(Data("abc\0".utf8))
        XCTAssertThrowsError(try limit.readNullTerminatedString(maxLength: 2))
    }

    func testRawLZ4NativeAndFallbackAtLengthBoundaries() throws {
        for n in [0, 1, 3, 4, 5, 12, 14, 15, 16, 254, 255, 256, 269, 270, 271, 510, 525, 65535, 65536, 65537] {
            var state: UInt32 = 97
            let noisy = Data((0..<n).map { _ in
                state = state &* 1664525 &+ 1013904223
                return UInt8(truncatingIfNeeded: state >> 24)
            })
            for raw in [noisy, Data(repeating: 81, count: n)] {
                let block = try LZ4Decoder.compress(raw)
                XCTAssertEqual(try LZ4Decoder.decompress(block, decompressedSize: n), raw, "size \(n)")
                XCTAssertEqual(try LZ4Decoder.decode(block, size: n, native: false), raw, "size \(n)")
            }
        }
    }

    func testOverlappingLongMatchAndMalformedLZ4() throws {
        let block = Data([0x1f, 65, 1, 0, 255, 0, 0x50, 1, 2, 3, 4, 5])
        let raw = Data(repeating: 65, count: 275) + Data([1, 2, 3, 4, 5])
        for native in [true, false] {
            XCTAssertEqual(try LZ4Decoder.decode(block, size: raw.count, native: native), raw)
            for n in [0, 279, 281, Int.max, -1] {
                XCTAssertThrowsError(try LZ4Decoder.decode(block, size: n, native: native))
            }
        }
        for block in [[], [0xf0], [0xf0, 255], [0x20, 65], [0x10, 65, 0], [0x10, 65, 0, 0],
                      [0x10, 65, 2, 0], [0x1f, 65, 1, 0], [0x10, 65, 1, 0]] as [[UInt8]] {
            XCTAssertThrowsError(try LZ4Decoder.decompress(Data(block), decompressedSize: 16))
        }
    }
}
