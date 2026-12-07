import XCTest
@testable import KabeCore

final class VirtualFileSystemTests: XCTestCase {
    func testDirectoryMountCaseInsensitiveLookupAndListing() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }

        try writeTextFile("shader", to: root.appendingPathComponent("Shaders/Common.frag"))
        try writeTextFile("scene", to: root.appendingPathComponent("scene.json"))
        try writeTextFile("text", to: root.appendingPathComponent("nested/File.TXT"))

        let mount = try DirectoryVFSMount(rootURL: root, mountName: "root")
        XCTAssertEqual(mount.mountName, "root")
        XCTAssertEqual(mount.fileCount, 3)
        XCTAssertTrue(mount.exists("shaders/common.frag"))
        XCTAssertTrue(mount.exists("SCENE.JSON"))
        XCTAssertEqual(try mount.readData("SHADERS/COMMON.FRAG"), Data("shader".utf8))
        XCTAssertEqual(mount.listFiles(prefix:"shaders"), ["Shaders/Common.frag"])
        XCTAssertTrue(mount.listFiles(prefix:"").contains("nested/File.TXT"))
    }

    func testDirectoryMountRejectsTraversalAndEscapingSymlinks() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let root = temporaryDirectory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let outsideURL = temporaryDirectory.appendingPathComponent("outside.txt")
        try writeTextFile("outside", to: outsideURL)

        let escapingLink = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(
            atPath: escapingLink.path(percentEncoded: false),
            withDestinationPath: outsideURL.path(percentEncoded: false)
        )

        let mount = try DirectoryVFSMount(rootURL: root)
        XCTAssertFalse(mount.exists("../outside.txt"))
        XCTAssertFalse(mount.exists("nested/../../outside.txt"))
        XCTAssertFalse(mount.exists("link.txt"))
        XCTAssertThrowsError(try mount.readData("../outside.txt"))
        XCTAssertThrowsError(try mount.readData("link.txt"))
    }

    func testDirectoryMountAllowsSymlinksContainedWithinRoot() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }

        let target = root.appendingPathComponent("target.txt")
        try writeTextFile("inside", to: target)
        let alias = root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(
            atPath: alias.path(percentEncoded: false),
            withDestinationPath: target.path(percentEncoded: false)
        )

        let mount = try DirectoryVFSMount(rootURL: root)
        XCTAssertTrue(mount.exists("ALIAS.TXT"))
        XCTAssertEqual(try mount.readData("alias.txt"), Data("inside".utf8))
    }

    func testDirectoryMountDynamicallyFindsNewFilesCaseInsensitively() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }

        let mount = try DirectoryVFSMount(rootURL: root)
        XCTAssertFalse(mount.exists("newfile.txt"))

        try writeTextFile("new", to: root.appendingPathComponent("NewFile.txt"))
        XCTAssertTrue(mount.exists("newfile.txt"))
        XCTAssertEqual(try mount.readData("NEWFILE.TXT"), Data("new".utf8))

        let refreshed = try mount.refreshed()
        XCTAssertTrue(refreshed.listFiles(prefix:"new").contains("NewFile.txt"))
    }

    func testCompositeVFSPrioritizesEarlierMountsAndUnionsListings() throws {
        let first = MemoryVFSMount(name: "first", files: [
            "shared.txt": Data("first".utf8),
            "first-only.txt": Data("a".utf8),
        ])
        let second = MemoryVFSMount(name: "second", files: [
            "shared.txt": Data("second".utf8),
            "second-only.txt": Data("b".utf8),
        ])
        let vfs = CompositeVFS(mounts: [first, second])

        XCTAssertEqual(try vfs.readString("SHARED.TXT"), "first")
        XCTAssertEqual(try vfs.readString("second-only.txt"), "b")
        XCTAssertTrue(vfs.exists("FIRST-ONLY.TXT"))
        XCTAssertEqual(
            vfs.listFiles(),
            ["first-only.txt", "second-only.txt", "shared.txt"]
        )

        let prepended = MemoryVFSMount(name: "prepended", files: ["shared.txt": Data("prepended".utf8)])
        vfs.prependMount(prepended)
        XCTAssertEqual(try vfs.readString("shared.txt"), "prepended")
    }

    func testVFSPathNormalizationAndStrictRejection() {
        XCTAssertEqual(VFSPath.normalize("\\assets\\.\\textures\\..\\image.png"), "assets/image.png")
        XCTAssertNil(VFSPath.strictNormalize("../secret"))
        XCTAssertNil(VFSPath.strictNormalize("safe/../../secret"))
        XCTAssertEqual(VFSPath.strictNormalize("/assets\\image.png"), "assets/image.png")
        XCTAssertTrue(VFSPath.isSafeRelativePath("assets/image.png"))
    }
}
