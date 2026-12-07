import XCTest
@testable import KabeCore

final class WorkshopScannerTests: XCTestCase {
    func testScanDiscoversWorkshopItemsAndMetadata() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let workshopRoot = temporaryDirectory.appendingPathComponent("workshop", isDirectory: true)
        let firstItem = workshopRoot.appendingPathComponent("123456", isDirectory: true)
        let secondItem = workshopRoot.appendingPathComponent("200000", isDirectory: true)
        try writeProject(directory: firstItem, title: "First", workshopID: 123456)
        try writeProject(directory: secondItem, title: "Second", workshopID: 200000)
        try writeTextFile("preview", to: firstItem.appendingPathComponent("preview.jpg"))
        try writeTextFile("scene", to: firstItem.appendingPathComponent("scene.json"))
        try writeTextFile("payload", to: secondItem.appendingPathComponent("preview.png"))

        let scanner = WorkshopScanner(workshopRoots: [workshopRoot], assetsPaths: [])
        let items = scanner.scan()

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.map(\.id), ["123456", "200000"])
        let first = try XCTUnwrap(items.first)
        XCTAssertEqual(first.project.title, "First")
        XCTAssertEqual(first.project.type, .scene)
        XCTAssertEqual(first.previewURL?.lastPathComponent, "preview.jpg")
        XCTAssertGreaterThan(first.sizeBytes, UInt64(0))
    }

    func testScanAcceptsDirectProjectDirectoryAndSkipsMalformedItems() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let directItem = temporaryDirectory.appendingPathComponent("custom-item", isDirectory: true)
        try writeProject(directory: directItem, title: "Custom", workshopID: 777)
        let malformed = temporaryDirectory.appendingPathComponent("malformed", isDirectory: true)
        try writeTextFile("{ not json", to: malformed.appendingPathComponent("project.json"))

        let directScanner = WorkshopScanner(workshopRoots: [directItem], assetsPaths: [])
        let directItems = directScanner.scan()
        XCTAssertEqual(directItems.count, 1)
        XCTAssertEqual(directItems.first?.id, "777")

        let parentScanner = WorkshopScanner(workshopRoots: [temporaryDirectory], assetsPaths: [])
        let ids = parentScanner.scan().map(\.id)
        XCTAssertTrue(ids.contains("777"))
        XCTAssertFalse(ids.contains("malformed"))
    }

    func testPreviewPathTraversalIsNotExposed() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let item = temporaryDirectory.appendingPathComponent("123", isDirectory: true)
        let projectJSON = """
        {"title":"BadPreview","type":"scene","file":"scene.json","preview":"../outside.jpg","workshopid":123}
        """
        try writeTextFile(projectJSON, to: item.appendingPathComponent("project.json"))
        try writeTextFile("outside", to: temporaryDirectory.appendingPathComponent("outside.jpg"))

        let scanner = WorkshopScanner(workshopRoots: [temporaryDirectory], assetsPaths: [])
        let scanned = try XCTUnwrap(scanner.scan().first)
        XCTAssertNil(scanned.previewURL)

        let symlinkedPreview = item.appendingPathComponent("preview.jpg")
        try FileManager.default.createSymbolicLink(
            atPath: symlinkedPreview.path(percentEncoded: false),
            withDestinationPath: temporaryDirectory.appendingPathComponent("outside.jpg").path(percentEncoded: false)
        )
        let symlinkProjectJSON = """
        {"title":"BadPreview","type":"scene","file":"scene.json","preview":"preview.jpg","workshopid":123}
        """
        try writeTextFile(symlinkProjectJSON, to: item.appendingPathComponent("project.json"))
        let symlinkedScan = try XCTUnwrap(scanner.scan().first)
        XCTAssertNil(symlinkedScan.previewURL)
    }

    func testDefaultPathsIncludeLibrariesDeclaredInLibraryFoldersVDF() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let steamapps = temporaryDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Steam", isDirectory: true)
            .appendingPathComponent("steamapps", isDirectory: true)
        let libraryFolders = steamapps.appendingPathComponent("libraryfolders.vdf")
        let vdf = """
        "libraryfolders"
        {
            "1"
            {
                "path"      "/tmp/Kabe Steam Library"
            }
            "2"      "/tmp/Kabe Legacy Library"
        }
        """
        try writeTextFile(vdf, to: libraryFolders)

        let roots = WorkshopScanner.defaultWorkshopRoots(homeDirectory: temporaryDirectory)
        let rootPaths = roots.map { $0.path(percentEncoded: false) }
        XCTAssertTrue(rootPaths.contains {
            withoutTrailingSlash($0) == "/tmp/Kabe Steam Library/steamapps/workshop/content/431960"
        })
        XCTAssertTrue(rootPaths.contains {
            withoutTrailingSlash($0) == "/tmp/Kabe Legacy Library/steamapps/workshop/content/431960"
        })
        XCTAssertTrue(rootPaths.contains(
            steamapps
                .appendingPathComponent("workshop", isDirectory: true)
                .appendingPathComponent("content", isDirectory: true)
                .appendingPathComponent("431960", isDirectory: true)
                .path(percentEncoded: false)
        ))

        let assets = WorkshopScanner.defaultAssetsPaths(homeDirectory: temporaryDirectory)
        XCTAssertTrue(assets.contains {
            withoutTrailingSlash($0.path(percentEncoded: false)) == "/tmp/Kabe Steam Library/steamapps/common/wallpaper_engine/assets"
        })
    }

    func testDefaultPathsIncludeCrossOverWhiskyAndParallelsSteamInstalls() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let crossOverBottle = temporaryDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("CrossOver", isDirectory: true)
            .appendingPathComponent("Bottles", isDirectory: true)
            .appendingPathComponent("Games", isDirectory: true)
        let whiskyBottle = temporaryDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Containers", isDirectory: true)
            .appendingPathComponent("com.isaacmarovitz.Whisky", isDirectory: true)
            .appendingPathComponent("Bottles", isDirectory: true)
            .appendingPathComponent("Steam Bottle", isDirectory: true)
        let parallelsVM = temporaryDirectory
            .appendingPathComponent("Parallels", isDirectory: true)
            .appendingPathComponent("Windows 11.pvm", isDirectory: true)
        for directory in [crossOverBottle, whiskyBottle, parallelsVM] {
            try FileManager.default.createDirectory(
                at: directory
                    .appendingPathComponent("drive_c", isDirectory: true)
                    .appendingPathComponent("Program Files (x86)", isDirectory: true)
                    .appendingPathComponent("Steam", isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        let rootPaths = WorkshopScanner.defaultWorkshopRoots(homeDirectory: temporaryDirectory).map {
            withoutTrailingSlash($0.path(percentEncoded: false))
        }
        XCTAssertTrue(rootPaths.contains(
            withoutTrailingSlash(crossOverBottle.path(percentEncoded: false)) + "/drive_c/Program Files (x86)/Steam/steamapps/workshop/content/431960"
        ))
        XCTAssertTrue(rootPaths.contains(
            withoutTrailingSlash(whiskyBottle.path(percentEncoded: false)) + "/drive_c/Program Files (x86)/Steam/steamapps/workshop/content/431960"
        ))
        XCTAssertTrue(rootPaths.contains(
            withoutTrailingSlash(parallelsVM.path(percentEncoded: false)) + "/drive_c/Program Files (x86)/Steam/steamapps/workshop/content/431960"
        ))

        let assetsPaths = WorkshopScanner.defaultAssetsPaths(homeDirectory: temporaryDirectory).map {
            withoutTrailingSlash($0.path(percentEncoded: false))
        }
        XCTAssertTrue(assetsPaths.contains(
            withoutTrailingSlash(crossOverBottle.path(percentEncoded: false)) + "/drive_c/Program Files (x86)/Steam/steamapps/common/wallpaper_engine/assets"
        ))
    }

    func testExternalVolumeSteamLibraryCandidatesAreShallowAndSafe() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let volume = temporaryDirectory.appendingPathComponent("GameDrive", isDirectory: true)
        try FileManager.default.createDirectory(
            at: volume.appendingPathComponent("SteamLibrary", isDirectory: true),
            withIntermediateDirectories: true
        )
        let bareVolume = temporaryDirectory.appendingPathComponent("BareSteamDisk", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bareVolume.appendingPathComponent("steamapps", isDirectory: true),
            withIntermediateDirectories: true
        )

        let roots = WorkshopScanner.externalSteamLibraryRoots(volumesDirectory: temporaryDirectory).map {
            withoutTrailingSlash($0.path(percentEncoded: false))
        }
        XCTAssertTrue(roots.contains(withoutTrailingSlash(volume.path(percentEncoded: false)) + "/SteamLibrary"))
        XCTAssertTrue(roots.contains(withoutTrailingSlash(bareVolume.path(percentEncoded: false))))
    }

    func testRuntimeVFSMountPriorityWallpaperPackageAssetsFallback() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let workshopRoot = temporaryDirectory.appendingPathComponent("workshop", isDirectory: true)
        let itemDirectory = workshopRoot.appendingPathComponent("123456", isDirectory: true)
        try writeProject(directory: itemDirectory, title: "Runtime", workshopID: 123456)
        try writeTextFile("loose", to: itemDirectory.appendingPathComponent("shared.txt"))

        try PackageWriter.write(
            files: [
                "shared.txt": Data("package".utf8),
                "inside.txt": Data("package-inside".utf8),
            ],
            to: itemDirectory.appendingPathComponent("scene.pkg")
        )
        try PackageWriter.write(
            files: ["gif-only.txt": Data("gif".utf8)],
            to: itemDirectory.appendingPathComponent("gifscene.pkg")
        )

        let assetsDirectory = temporaryDirectory.appendingPathComponent("assets", isDirectory: true)
        try writeTextFile("assets", to: assetsDirectory.appendingPathComponent("asset-only.txt"))
        try writeTextFile("assets-shadowed", to: assetsDirectory.appendingPathComponent("inside.txt"))

        let fallback = MemoryVFSMount(name: "fallback", files: [
            "fallback-only.txt": Data("fallback".utf8),
            "asset-only.txt": Data("fallback-shadowed".utf8),
        ])
        let scanner = WorkshopScanner(workshopRoots: [workshopRoot], assetsPaths: [assetsDirectory])
        let item = try XCTUnwrap(scanner.scan().first)
        let vfs = try scanner.makeRuntimeVFS(for: item, fallbackMounts: [fallback])

        XCTAssertEqual(try vfs.readString("shared.txt"), "loose")
        XCTAssertEqual(try vfs.readString("inside.txt"), "package-inside")
        XCTAssertEqual(try vfs.readString("GIF-ONLY.TXT"), "gif")
        XCTAssertEqual(try vfs.readString("asset-only.txt"), "assets")
        XCTAssertEqual(try vfs.readString("fallback-only.txt"), "fallback")
        XCTAssertFalse(vfs.exists("missing.txt"))
    }

    private func withoutTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private func writeProject(directory: URL, title: String, workshopID: Int) throws {
        let json = """
        {
          "title": "\(title)",
          "type": "scene",
          "file": "scene.json",
          "preview": "preview.jpg",
          "workshopid": \(workshopID),
          "general": { "properties": {} }
        }
        """
        try writeTextFile(json, to: directory.appendingPathComponent("project.json"))
    }
}
