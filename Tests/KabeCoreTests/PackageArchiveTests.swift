import XCTest
@testable import KabeCore

final class PackageArchiveTests: XCTestCase {
    func testPackageWriterAndArchiveRoundTrip() throws {
        let textureData = Data([0x54, 0x45, 0x58, 1, 2, 3])
        let scriptData = Data("console.log('ok')".utf8)
        let files = [
            "textures\\diffuse.tex": textureData,
            "/scripts/main.js": scriptData,
            "nested/empty.bin": Data(),
        ]

        let packageData = try PackageWriter.write(files: files)
        let archive = try PackageArchive(data: packageData)

        XCTAssertEqual(archive.version, "PKGV0002")
        XCTAssertEqual(archive.entries.count, 3)
        XCTAssertTrue(archive.exists("textures/diffuse.tex"))
        XCTAssertTrue(archive.exists("TEXTURES/DIFFUSE.TEX"))
        XCTAssertEqual(try archive.readData("textures/diffuse.tex"), textureData)
        XCTAssertEqual(try archive.readData("SCRIPTS/MAIN.JS"), scriptData)
        XCTAssertEqual(try archive.readData("nested/empty.bin"), Data())
        XCTAssertEqual(archive.listFiles(prefix:"nested"), ["nested/empty.bin"])
        XCTAssertEqual(archive.entry(named:"scripts/main.js")?.length, UInt32(scriptData.count))
    }

    func testMemoryMappedPackageURLRoundTrip() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let packageURL = temporaryDirectory.appendingPathComponent("scene.pkg")
        let payload = Data((0..<4096).map { UInt8($0 % 251) })
        try PackageWriter.write(files: ["assets/payload.bin": payload], to: packageURL)

        let archive = try PackageArchive(contentsOf: packageURL)
        XCTAssertEqual(archive.mountName, "scene.pkg")
        XCTAssertEqual(try archive.readData("ASSETS/PAYLOAD.BIN"), payload)
    }

    func testMPKGMagicIsAccepted() throws {
        let data = try PackageWriter.write(files: ["a.txt": Data("mobile".utf8)], version: "PKGM0019")
        let archive = try PackageArchive(data: data)
        XCTAssertEqual(archive.version, "PKGM0019")
        XCTAssertEqual(try archive.readData("A.TXT"), Data("mobile".utf8))
    }

    func testSupportedDesktopPackageVersionsAreAccepted() throws {
        for version in ["PKGV0001", "PKGV0002", "PKGV0018"] {
            let data = try PackageWriter.write(files: ["a.txt": Data(version.utf8)], version: version)
            let archive = try PackageArchive(data: data)
            XCTAssertEqual(archive.version, version)
            XCTAssertEqual(try archive.readData("a.txt"), Data(version.utf8))
        }
    }

    func testExtractAllWritesNestedEntries() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let files = [
            "scene.json": Data("{}".utf8),
            "nested/deep/file.txt": Data("payload".utf8),
        ]
        let packageData = try PackageWriter.write(files: files)
        let archive = try PackageArchive(data: packageData)
        let outputDirectory = temporaryDirectory.appendingPathComponent("extracted", isDirectory: true)

        let written = try archive.extractAll(to: outputDirectory)
        XCTAssertEqual(written.count, 2)
        XCTAssertEqual(try String(contentsOf: outputDirectory.appendingPathComponent("scene.json"), encoding: .utf8), "{}")
        XCTAssertEqual(
            try String(contentsOf: outputDirectory.appendingPathComponent("nested/deep/file.txt"), encoding: .utf8),
            "payload"
        )
    }

    func testExtractAllRefusesSymlinkEscapeInOutputDirectory() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let outputDirectory = temporaryDirectory.appendingPathComponent("out", isDirectory: true)
        let outsideDirectory = temporaryDirectory.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: outputDirectory.appendingPathComponent("nested").path(percentEncoded: false),
            withDestinationPath: outsideDirectory.path(percentEncoded: false)
        )

        let archive = try PackageArchive(data: PackageWriter.write(files: ["nested/file.txt": Data("x".utf8)]))
        XCTAssertThrowsError(try archive.extractAll(to: outputDirectory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideDirectory.appendingPathComponent("file.txt").path(percentEncoded: false)))
    }

    func testRejectsTruncatedAndMalformedPackages() {
        XCTAssertThrowsError(try PackageArchive(data: Data()))
        XCTAssertThrowsError(try PackageArchive(data: Data([0xff, 0xff, 0xff, 0xff])))

        var truncatedTable = Data()
        appendLengthPrefixedString("PKGV0002", to: &truncatedTable)
        appendUInt32LE(1, to: &truncatedTable)
        XCTAssertThrowsError(try PackageArchive(data: truncatedTable))

        var unsupported = Data()
        appendLengthPrefixedString("ZIP!", to: &unsupported)
        appendUInt32LE(0, to: &unsupported)
        XCTAssertThrowsError(try PackageArchive(data: unsupported)) { error in
            guard case KabeError.unsupportedVersion = error else {
                return XCTFail("Expected unsupportedVersion, got \(error)")
            }
        }
    }

    func testRejectsOutOfBoundsEntryRanges() {
        let data = rawPackage(path: "x.bin", offset: 0, length: 1, payload: Data())
        XCTAssertThrowsError(try PackageArchive(data: data)) { error in
            guard case KabeError.corruptedData = error else {
                return XCTFail("Expected corruptedData, got \(error)")
            }
        }

        let overflowing = rawPackage(path: "x.bin", offset: UInt32.max, length: 2, payload: Data([1, 2, 3]))
        XCTAssertThrowsError(try PackageArchive(data: overflowing))
    }

    func testRejectsDirectoryTraversalInArchiveAndWriter() {
        let data = rawPackage(path: "../evil.txt", offset: 0, length: 0, payload: Data())
        XCTAssertThrowsError(try PackageArchive(data: data))
        XCTAssertThrowsError(try PackageWriter.write(files: ["../evil.txt": Data()]))
        XCTAssertThrowsError(try PackageWriter.write(files: ["safe/../../evil.txt": Data()]))
    }

    func testWriterRejectsAmbiguousCaseDuplicates() {
        XCTAssertThrowsError(
            try PackageWriter.write(entries: [
                (path: "Shaders/common.h", data: Data()),
                (path: "shaders/COMMON.H", data: Data()),
            ])
        )
    }

    private func rawPackage(path: String, offset: UInt32, length: UInt32, payload: Data) -> Data {
        var data = Data()
        appendLengthPrefixedString("PKGV0002", to: &data)
        appendUInt32LE(1, to: &data)
        appendLengthPrefixedString(path, to: &data)
        appendUInt32LE(offset, to: &data)
        appendUInt32LE(length, to: &data)
        data.append(payload)
        return data
    }

    private func appendLengthPrefixedString(_ string: String, to data: inout Data) {
        let bytes = Data(string.utf8)
        appendUInt32LE(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [
            UInt8(value & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 24) & 0xff),
        ])
    }
}
