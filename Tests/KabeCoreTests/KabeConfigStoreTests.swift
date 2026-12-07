import XCTest
@testable import KabeCore

final class KabeConfigStoreTests: XCTestCase {
    func testConfigurationSaveLoadRoundTrip() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let configURL = temporaryDirectory
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("config.json")
        let wallpaperDirectory = temporaryDirectory.appendingPathComponent("wallpaper", isDirectory: true)
        let assetsDirectory = temporaryDirectory.appendingPathComponent("assets", isDirectory: true)
        let workshopDirectory = temporaryDirectory.appendingPathComponent("workshop", isDirectory: true)

        var configuration = KabeConfiguration()
        configuration.setActiveWallpaper(
            ActiveWallpaperReference(wallpaperID: "123456", directoryURL: wallpaperDirectory),
            forDisplay: "display-main"
        )
        configuration.setPropertyOverride(.number(42), key: "strength", wallpaperID: "123456")
        configuration.setPropertyOverride(.color(r: 0.1, g: 0.2, b: 0.3), key: "tint", wallpaperID: "123456")
        configuration.powerPolicy.targetFPS = 30
        configuration.powerPolicy.lowPowerModeAction = .throttleFPS
        configuration.assetsPath = assetsDirectory
        configuration.customWorkshopPaths = [workshopDirectory]
        configuration.audioCaptureEnabled = true
        configuration.preferredLocale = "zh-CHS"
        configuration.setFavoriteWallpaper(true, id: "123456")
        configuration.setFavoriteWallpaper(true, id: "123456")
        configuration.setFavoriteWallpaper(true, id: "200000")
        configuration.hideDockIconWhenClosed = false
        configuration.playlist = WallpaperPlaylistConfig(enabled: true, intervalMinutes: 15, shuffle: true, favoritesOnly: true)

        try KabeConfigStore.write(configuration, to: configURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)))

        let loaded = try KabeConfigStore.load(from: configURL)
        XCTAssertEqual(loaded, configuration)
        XCTAssertEqual(loaded.activeWallpaper(forDisplay:"display-main")?.wallpaperID, "123456")
        XCTAssertEqual(loaded.propertyOverrides(for:"123456")["strength"], .number(42))
        XCTAssertEqual(loaded.powerPolicy.targetFPS, 30)
        XCTAssertEqual(loaded.assetsPath, assetsDirectory)
        XCTAssertEqual(loaded.customWorkshopPaths, [workshopDirectory])
        XCTAssertTrue(loaded.audioCaptureEnabled)
        XCTAssertEqual(loaded.preferredLocale, "zh-CHS")
        XCTAssertEqual(loaded.favoriteWallpaperIDs, ["123456", "200000"])
        XCTAssertFalse(loaded.hideDockIconWhenClosed)
        XCTAssertEqual(loaded.playlist, WallpaperPlaylistConfig(enabled: true, intervalMinutes: 15, shuffle: true, favoritesOnly: true))
    }

    func testStoreInitializationSaveUpdateAndReload() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let configURL = temporaryDirectory.appendingPathComponent("config.json")
        let store = try KabeConfigStore(fileURL: configURL)
        XCTAssertEqual(store.configuration, KabeConfiguration())
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)))

        var configuration = store.configuration
        configuration.audioCaptureEnabled = true
        try store.save(configuration)
        XCTAssertTrue(FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)))

        let updated = try store.update { config in
            config.setActiveWallpaper(ActiveWallpaperReference(wallpaperID: "999"), forDisplay: "display")
            config.setPropertyOverride(.bool(true), key: "enabled", wallpaperID: "999")
        }
        XCTAssertEqual(updated.activeWallpaper(forDisplay:"display")?.wallpaperID, "999")
        XCTAssertEqual(store.configuration.propertyOverrides(for:"999")["enabled"], .bool(true))

        var external = store.configuration
        external.preferredLocale = "en-US"
        try KabeConfigStore.write(external, to: configURL)
        try store.reload()
        XCTAssertEqual(store.configuration.preferredLocale, "en-US")
    }

    func testStoreCreateIfMissingAndCorruptFileBehavior() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(temporaryDirectory) }

        let createdURL = temporaryDirectory.appendingPathComponent("created/config.json")
        _ = try KabeConfigStore(fileURL: createdURL, createIfMissing: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdURL.path(percentEncoded: false)))

        let corruptURL = temporaryDirectory.appendingPathComponent("corrupt.json")
        try writeTextFile("{ not valid json", to: corruptURL)
        XCTAssertThrowsError(try KabeConfigStore(fileURL: corruptURL)) { error in
            guard case KabeError.invalidFormat = error else {
                return XCTFail("Expected invalidFormat, got \(error)")
            }
        }
    }

    func testLegacyStringActiveWallpaperValueDecodes() throws {
        let json = """
        {
          "schemaVersion": 1,
          "activeWallpapersByDisplay": {
            "display-main": "123456"
          },
          "audioCaptureEnabled": true,
          "powerPolicy": { "targetFPS": 24 }
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let configuration = try JSONDecoder().decode(KabeConfiguration.self, from: data)
        XCTAssertEqual(configuration.activeWallpaper(forDisplay:"display-main")?.wallpaperID, "123456")
        XCTAssertNil(configuration.activeWallpaper(forDisplay:"display-main")?.directoryURL)
        XCTAssertTrue(configuration.audioCaptureEnabled)
        XCTAssertEqual(configuration.powerPolicy.targetFPS, 24)
        XCTAssertEqual(configuration.powerPolicy.batteryFPS, 30)
        XCTAssertEqual(configuration.favoriteWallpaperIDs, [])
        XCTAssertTrue(configuration.hideDockIconWhenClosed)
        XCTAssertEqual(configuration.playlist, .default)
    }

    func testPlaylistAndFavoriteDefaultsAndNormalization() throws {
        let json = """
        {
          "schemaVersion": 1,
          "playlist": {
            "enabled": true,
            "intervalMinutes": 22
          }
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let configuration = try JSONDecoder().decode(KabeConfiguration.self, from: data)
        XCTAssertEqual(configuration.playlist, WallpaperPlaylistConfig(enabled: true, intervalMinutes: 15, shuffle: false, favoritesOnly: false))

        var mutable = KabeConfiguration(favoriteWallpaperIDs: [" 1 ", "", "1", "2"])
        XCTAssertEqual(mutable.favoriteWallpaperIDs, ["1", "2"])
        mutable.setFavoriteWallpaper(false, id: "1")
        XCTAssertEqual(mutable.favoriteWallpaperIDs, ["2"])
        mutable.setFavoriteWallpaper(true, id: "3")
        mutable.setFavoriteWallpaper(true, id: "3")
        XCTAssertEqual(mutable.favoriteWallpaperIDs, ["2", "3"])
        XCTAssertTrue(mutable.isFavoriteWallpaper("3"))
    }

    func testUserPropertyValueUsesStableJSONAndReadsLegacyEncoding() throws {
        let encoded = try JSONEncoder().encode(UserPropertyValue.number(42))
        XCTAssertEqual(String(data: encoded, encoding: .utf8), #"{"number":42}"#)

        let legacyData = try XCTUnwrap(#"{"number":{"_0":42}}"#.data(using: .utf8))
        XCTAssertEqual(try JSONDecoder().decode(UserPropertyValue.self, from: legacyData), .number(42))

        let colorData = try JSONEncoder().encode(UserPropertyValue.color(r: 0.1, g: 0.2, b: 0.3))
        XCTAssertEqual(
            try JSONDecoder().decode(UserPropertyValue.self, from: colorData),
            .color(r: 0.1, g: 0.2, b: 0.3)
        )
    }

    func testPropertyOverrideRemoval() {
        var configuration = KabeConfiguration()
        configuration.setPropertyOverride(.string("value"), key: "name", wallpaperID: "1")
        XCTAssertEqual(configuration.propertyOverrides(for:"1")["name"], .string("value"))
        configuration.setPropertyOverride(nil, key: "name", wallpaperID: "1")
        XCTAssertTrue(configuration.propertyOverrides(for:"1").isEmpty)
        XCTAssertNil(configuration.propertyOverridesByWallpaper["1"])

        configuration.setPropertyOverride(.bool(false), key: "enabled", wallpaperID: "1")
        configuration.clearPropertyOverrides(for: "1")
        XCTAssertTrue(configuration.propertyOverrides(for:"1").isEmpty)
    }

    func testDefaultFileURLUsesApplicationSupport() {
        let home = URL(fileURLWithPath: "/tmp/kabe-home", isDirectory: true)
        let url = KabeConfigStore.defaultFileURL(homeDirectory: home)
        XCTAssertEqual(
            url.path(percentEncoded: false),
            "/tmp/kabe-home/Library/Application Support/Kabe/config.json"
        )
    }
}
