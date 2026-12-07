import Foundation

public struct ActiveWallpaperReference: Codable, Sendable, Equatable {
    public var wallpaperID: String
    public var directoryURL: URL?

    public init(wallpaperID: String, directoryURL: URL? = nil) {
        self.wallpaperID = wallpaperID
        self.directoryURL = directoryURL
    }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer(), let wallpaperID = try? container.decode(String.self) {
            self.init(wallpaperID: wallpaperID)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let wallpaperID = try container.decodeIfPresent(String.self, forKey: .wallpaperID)
            ?? container.decodeIfPresent(String.self, forKey: .id)
            ?? ""
        self.init(
            wallpaperID: wallpaperID,
            directoryURL: try container.decodeIfPresent(URL.self, forKey: .directoryURL)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(wallpaperID, forKey: .wallpaperID)
        if let directoryURL {
            try container.encode(directoryURL, forKey: .directoryURL)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case wallpaperID
        case id
        case directoryURL
    }
}

public struct KabeConfiguration: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var activeWallpapersByDisplay: [String: ActiveWallpaperReference]
    public var propertyOverridesByWallpaper: [String: [String: UserPropertyValue]]
    public var powerPolicy: PowerPolicy
    public var assetsPath: URL?
    public var customWorkshopPaths: [URL]
    public var audioCaptureEnabled: Bool
    public var preferredLocale: String?
    public var favoriteWallpaperIDs: [String]
    public var hideDockIconWhenClosed: Bool
    public var playlist: WallpaperPlaylistConfig

    public init(
        schemaVersion: Int = KabeConfiguration.currentSchemaVersion,
        activeWallpapersByDisplay: [String: ActiveWallpaperReference] = [:],
        propertyOverridesByWallpaper: [String: [String: UserPropertyValue]] = [:],
        powerPolicy: PowerPolicy = .balanced,
        assetsPath: URL? = nil,
        customWorkshopPaths: [URL] = [],
        audioCaptureEnabled: Bool = false,
        preferredLocale: String? = nil,
        favoriteWallpaperIDs: [String] = [],
        hideDockIconWhenClosed: Bool = true,
        playlist: WallpaperPlaylistConfig = .default
    ) {
        self.schemaVersion = schemaVersion
        self.activeWallpapersByDisplay = activeWallpapersByDisplay
        self.propertyOverridesByWallpaper = propertyOverridesByWallpaper
        self.powerPolicy = powerPolicy
        self.assetsPath = assetsPath
        self.customWorkshopPaths = customWorkshopPaths
        self.audioCaptureEnabled = audioCaptureEnabled
        self.preferredLocale = preferredLocale
        self.favoriteWallpaperIDs = Self.deduplicatedWallpaperIDs(favoriteWallpaperIDs)
        self.hideDockIconWhenClosed = hideDockIconWhenClosed
        self.playlist = playlist
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            schemaVersion: try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion,
            activeWallpapersByDisplay: try container.decodeIfPresent([String: ActiveWallpaperReference].self, forKey: .activeWallpapersByDisplay) ?? [:],
            propertyOverridesByWallpaper: try container.decodeIfPresent([String: [String: UserPropertyValue]].self, forKey: .propertyOverridesByWallpaper) ?? [:],
            powerPolicy: try container.decodeIfPresent(PowerPolicy.self, forKey: .powerPolicy) ?? .balanced,
            assetsPath: try container.decodeIfPresent(URL.self, forKey: .assetsPath),
            customWorkshopPaths: try container.decodeIfPresent([URL].self, forKey: .customWorkshopPaths) ?? [],
            audioCaptureEnabled: try container.decodeIfPresent(Bool.self, forKey: .audioCaptureEnabled) ?? false,
            preferredLocale: try container.decodeIfPresent(String.self, forKey: .preferredLocale),
            favoriteWallpaperIDs: try container.decodeIfPresent([String].self, forKey: .favoriteWallpaperIDs) ?? [],
            hideDockIconWhenClosed: try container.decodeIfPresent(Bool.self, forKey: .hideDockIconWhenClosed) ?? true,
            playlist: try container.decodeIfPresent(WallpaperPlaylistConfig.self, forKey: .playlist) ?? .default
        )
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case activeWallpapersByDisplay
        case propertyOverridesByWallpaper
        case powerPolicy
        case assetsPath
        case customWorkshopPaths
        case audioCaptureEnabled
        case preferredLocale
        case favoriteWallpaperIDs
        case hideDockIconWhenClosed
        case playlist
    }

    public func activeWallpaper(forDisplay displayID: String) -> ActiveWallpaperReference? {
        activeWallpapersByDisplay[displayID]
    }

    public mutating func setActiveWallpaper(_ wallpaper: ActiveWallpaperReference?, forDisplay displayID: String) {
        activeWallpapersByDisplay[displayID] = wallpaper
    }

    public mutating func setActiveWallpaper(id: String, directoryURL: URL? = nil, forDisplay displayID: String) {
        setActiveWallpaper(ActiveWallpaperReference(wallpaperID: id, directoryURL: directoryURL), forDisplay: displayID)
    }

    public func propertyOverrides(for wallpaperID: String) -> [String: UserPropertyValue] {
        propertyOverridesByWallpaper[wallpaperID] ?? [:]
    }

    public mutating func setPropertyOverride(_ value: UserPropertyValue?, key: String, wallpaperID: String) {
        var overrides = propertyOverridesByWallpaper[wallpaperID] ?? [:]
        overrides[key] = value
        propertyOverridesByWallpaper[wallpaperID] = overrides.isEmpty ? nil : overrides
    }

    public mutating func clearPropertyOverrides(for wallpaperID: String) {
        propertyOverridesByWallpaper.removeValue(forKey: wallpaperID)
    }

    public func isFavoriteWallpaper(_ wallpaperID: String) -> Bool {
        favoriteWallpaperIDs.contains(wallpaperID)
    }

    public mutating func setFavoriteWallpaper(_ isFavorite: Bool, id wallpaperID: String) {
        let trimmedID = wallpaperID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return }
        if isFavorite {
            guard !favoriteWallpaperIDs.contains(trimmedID) else { return }
            favoriteWallpaperIDs.append(trimmedID)
        } else {
            favoriteWallpaperIDs.removeAll { $0 == trimmedID }
        }
    }

    private static func deduplicatedWallpaperIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ids {
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, seen.insert(trimmedID).inserted else { continue }
            result.append(trimmedID)
        }
        return result
    }
}

public final class KabeConfigStore: @unchecked Sendable {
    public let fileURL: URL

    private let lock = NSLock()
    private var storedConfiguration: KabeConfiguration

    public init(fileURL: URL = KabeConfigStore.defaultFileURL(), createIfMissing: Bool = false) throws {
        let standardizedURL = fileURL.standardizedFileURL
        self.fileURL = standardizedURL

        if FileManager.default.fileExists(atPath: standardizedURL.path(percentEncoded: false)) {
            self.storedConfiguration = try Self.load(from: standardizedURL)
        } else {
            self.storedConfiguration = KabeConfiguration()
            if createIfMissing {
                try Self.write(storedConfiguration, to: standardizedURL)
            }
        }
    }

    public var configuration: KabeConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return storedConfiguration
    }

    public func reload() throws {
        let loaded = try Self.load(from: fileURL)
        lock.lock()
        storedConfiguration = loaded
        lock.unlock()
    }

    public func save() throws {
        try save(configuration)
    }

    public func save(_ configuration: KabeConfiguration) throws {
        lock.lock()
        do {
            try Self.write(configuration, to: fileURL)
            storedConfiguration = configuration
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
    }

    @discardableResult
    public func update(_ mutate: (inout KabeConfiguration) throws -> Void) throws -> KabeConfiguration {
        lock.lock()
        var copy = storedConfiguration
        do {
            try mutate(&copy)
            try Self.write(copy, to: fileURL)
            storedConfiguration = copy
            lock.unlock()
            return copy
        } catch {
            lock.unlock()
            throw error
        }
    }

    public static func defaultFileURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        var url = homeDirectory
        url.appendPathComponent("Library", isDirectory: true)
        url.appendPathComponent("Application Support", isDirectory: true)
        url.appendPathComponent("Kabe", isDirectory: true)
        url.appendPathComponent("config.json", isDirectory: false)
        return url.standardizedFileURL
    }

    public static func load(from url: URL) throws -> KabeConfiguration {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw KabeError.ioError("Unable to read config at \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
        do {
            return try JSONDecoder().decode(KabeConfiguration.self, from: data)
        } catch {
            throw KabeError.invalidFormat("Unable to parse config at \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }

    public static func save(_ configuration: KabeConfiguration, to url: URL) throws {
        try write(configuration, to: url)
    }

    public static func write(_ configuration: KabeConfiguration, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        let data: Data
        do {
            data = try encoder.encode(configuration)
        } catch {
            throw KabeError.invalidFormat("Unable to encode Kabe configuration: \(error.localizedDescription)")
        }

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            throw KabeError.ioError("Unable to write config at \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }
}
