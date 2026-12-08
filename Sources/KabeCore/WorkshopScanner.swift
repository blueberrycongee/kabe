import Foundation

public struct WorkshopItem: Codable, Sendable, Equatable {
    public var id: String
    public var directoryURL: URL
    public var project: WallpaperProject
    public var previewURL: URL?
    public var sizeBytes: UInt64

    public init(
        id: String,
        directoryURL: URL,
        project: WallpaperProject,
        previewURL: URL?,
        sizeBytes: UInt64
    ) {
        self.id = id
        self.directoryURL = directoryURL
        self.project = project
        self.previewURL = previewURL
        self.sizeBytes = sizeBytes
    }
}

public struct WorkshopScanner: Sendable {
    public var workshopRoots: [URL]
    public var assetsPaths: [URL]
    public var maximumScanDepth: Int

    public init(
        workshopRoots: [URL]? = nil,
        assetsPaths: [URL]? = nil,
        additionalWorkshopRoots: [URL] = [],
        additionalAssetsPaths: [URL] = [],
        maximumScanDepth: Int = 2
    ) {
        self.workshopRoots = Self.deduplicatedURLs((workshopRoots ?? Self.defaultWorkshopRoots()) + additionalWorkshopRoots)
        self.assetsPaths = Self.deduplicatedURLs((assetsPaths ?? Self.defaultAssetsPaths()) + additionalAssetsPaths)
        self.maximumScanDepth = max(0, maximumScanDepth)
    }

    public static func defaultKabeWorkshopsDirectory(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        appendingPathComponents(
            ["Library", "Application Support", "Kabe", "Workshops"],
            to: homeDirectory,
            isDirectory: true
        )
    }

    public static func defaultWorkshopRoots(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var roots = [defaultKabeWorkshopsDirectory(homeDirectory: homeDirectory)]
        roots.append(contentsOf: steamLibraryRoots(homeDirectory: homeDirectory).map {
            appendingPathComponents(["steamapps", "workshop", "content", "431960"], to: $0, isDirectory: true)
        })
        return deduplicatedURLs(roots)
    }

    public static func defaultAssetsPaths(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var result: [URL] = []
        for libraryRoot in steamLibraryRoots(homeDirectory: homeDirectory) {
            let steamapps = appendingPathComponents(["steamapps"], to: libraryRoot, isDirectory: true)
            result.append(appendingPathComponents(["common", "wallpaper_engine", "assets"], to: steamapps, isDirectory: true))
            result.append(appendingPathComponents(["common", "Wallpaper Engine", "assets"], to: steamapps, isDirectory: true))
        }
        return deduplicatedURLs(result)
    }

    public func scan() -> [WorkshopItem] {
        var items: [WorkshopItem] = []
        var seenDirectories = Set<String>()

        for root in workshopRoots {
            for directory in projectDirectories(under: root) {
                let identity = directory.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                guard seenDirectories.insert(identity).inserted else { continue }
                if let item = try? scanItem(at: directory) {
                    items.append(item)
                }
            }
        }

        return items.sorted { lhs, rhs in
            if let leftID = UInt64(lhs.id), let rightID = UInt64(rhs.id), leftID != rightID {
                return leftID < rightID
            }
            return lhs.id.localizedCaseInsensitiveCompare(rhs.id) == .orderedAscending
        }
    }

    public func scanItem(at directoryURL: URL) throws -> WorkshopItem {
        let directory = directoryURL.standardizedFileURL
        guard let projectURL = Self.childURL(named: "project.json", in: directory, caseInsensitive: true) else {
            throw KabeError.fileNotFound("project.json in \(directory.path(percentEncoded: false))")
        }
        let project = try WallpaperProject(contentsOf: projectURL)
        let directoryName = directory.lastPathComponent
        let id = directoryName.allSatisfy(\.isNumber) && !directoryName.isEmpty
            ? directoryName
            : (project.workshopID ?? directoryName)

        return WorkshopItem(
            id: id,
            directoryURL: directory,
            project: project,
            previewURL: resolvePreviewURL(projectPreviewPath: project.preview, in: directory),
            sizeBytes: Self.directorySizeBytes(at: directory)
        )
    }

    public func makeRuntimeVFS(
        for item: WorkshopItem,
        assetsPath: URL? = nil,
        fallbackMounts: [any VFSMount] = []
    ) throws -> CompositeVFS {
        try makeRuntimeVFS(
            wallpaperDirectory: item.directoryURL,
            assetsPath: assetsPath,
            fallbackMounts: fallbackMounts
        )
    }

    public func makeRuntimeVFS(
        wallpaperDirectory: URL,
        assetsPath: URL? = nil,
        fallbackMounts: [any VFSMount] = []
    ) throws -> CompositeVFS {
        var mounts: [any VFSMount] = []
        mounts.append(try DirectoryVFSMount(rootURL: wallpaperDirectory, mountName: "wallpaper"))

        for packageName in ["scene.pkg", "gifscene.pkg"] {
            if let packageURL = Self.childURL(named: packageName, in: wallpaperDirectory, caseInsensitive: true) {
                mounts.append(try PackageArchive(contentsOf: packageURL, mountName: packageName))
            }
        }

        if let resolvedAssetsPath = resolveAssetsDirectory(explicitPath: assetsPath) {
            mounts.append(try DirectoryVFSMount(rootURL: resolvedAssetsPath, mountName: "assets"))
        }

        mounts.append(contentsOf: fallbackMounts)
        return CompositeVFS(mounts: mounts)
    }

    public func firstAvailableAssetsPath() -> URL? {
        for path in assetsPaths {
            if let resolved = resolveAssetsDirectory(explicitPath: path) {
                return resolved
            }
        }
        return nil
    }

    private func resolveAssetsDirectory(explicitPath: URL?) -> URL? {
        let candidates: [URL]
        if let explicitPath {
            candidates = [explicitPath]
        } else {
            candidates = assetsPaths
        }

        for candidate in candidates {
            let standardized = candidate.standardizedFileURL
            if standardized.lastPathComponent.lowercased() == "assets" {
                if Self.isDirectory(standardized) { return standardized }
            } else {
                let assetsChild = standardized.appendingPathComponent("assets", isDirectory: true)
                if Self.isDirectory(assetsChild) { return assetsChild }
                if Self.isDirectory(standardized), standardized.lastPathComponent.lowercased() == "assets" {
                    return standardized
                }
            }
        }
        return nil
    }

    private func projectDirectories(under root: URL) -> [URL] {
        let standardizedRoot = root.standardizedFileURL
        guard Self.isDirectory(standardizedRoot) else { return [] }
        if Self.childURL(named: "project.json", in: standardizedRoot, caseInsensitive: true) != nil {
            return [standardizedRoot]
        }

        var result: [URL] = []
        var queue: [(url: URL, depth: Int)] = [(standardizedRoot, 0)]
        var visited = Set<String>()

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let identity = current.url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
            guard visited.insert(identity).inserted else { continue }

            if Self.childURL(named: "project.json", in: current.url, caseInsensitive: true) != nil {
                result.append(current.url)
                continue
            }
            guard current.depth < maximumScanDepth else { continue }

            guard let children = try? FileManager.default.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else {
                continue
            }

            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true,
                      values.isSymbolicLink != true else {
                    continue
                }
                queue.append((child.standardizedFileURL, current.depth + 1))
            }
        }
        return result
    }

    private func resolvePreviewURL(projectPreviewPath: String?, in directory: URL) -> URL? {
        if let projectPreviewPath,
           let normalized = VFSPath.strictNormalize(projectPreviewPath),
           !normalized.isEmpty,
           let explicitPreview = Self.resolveContainedFile(named: normalized, in: directory) {
            return explicitPreview
        }

        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return nil
        }
        let rootRealPath = Self.realPath(for: directory)
        return children
            .filter { $0.lastPathComponent.lowercased().hasPrefix("preview.") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first { child in
                guard let values = try? child.resourceValues(forKeys: [.isRegularFileKey]),
                      values.isRegularFile == true else {
                    return false
                }
                return Self.path(Self.realPath(for: child), isInsideOrEqualTo: rootRealPath)
            }
    }

    private static func resolveContainedFile(named normalizedPath: String, in directory: URL) -> URL? {
        let rootRealPath = realPath(for: directory)
        var currentURL = directory

        for component in normalizedPath.split(separator: "/").map(String.init) {
            var candidate = currentURL.appendingPathComponent(component, isDirectory: false)
            if !FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: currentURL.path(percentEncoded: false)),
                      let match = names.first(where: { $0.caseInsensitiveCompare(component) == .orderedSame }) else {
                    return nil
                }
                candidate = currentURL.appendingPathComponent(match, isDirectory: false)
            }
            guard path(realPath(for: candidate), isInsideOrEqualTo: rootRealPath) else { return nil }
            currentURL = candidate
        }

        guard let values = try? currentURL.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else {
            return nil
        }
        return currentURL
    }

    private static func realPath(for url: URL) -> String {
        let inputPath = url.path(percentEncoded: false)
        if let resolved = realpath(inputPath, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
    }

    private static func path(_ candidate: String, isInsideOrEqualTo root: String) -> Bool {
        if candidate == root { return true }
        if root == "/" { return candidate.hasPrefix("/") }
        return candidate.hasPrefix(root + "/")
    }

    private static func directorySizeBytes(at directory: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }

        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let fileSize = values.fileSize,
                  fileSize > 0 else {
                continue
            }
            total &+= UInt64(fileSize)
        }
        return total
    }

    private static func steamLibraryRoots(homeDirectory: URL) -> [URL] {
        let primarySteamRoot = appendingPathComponents(
            ["Library", "Application Support", "Steam"],
            to: homeDirectory,
            isDirectory: true
        )
        var roots = [primarySteamRoot]
        let libraryFoldersURL = appendingPathComponents(["steamapps", "libraryfolders.vdf"], to: primarySteamRoot, isDirectory: false)
        roots.append(contentsOf: parseLibraryFolders(at: libraryFoldersURL))
        roots.append(contentsOf: compatibilitySteamLibraryRoots(homeDirectory: homeDirectory))
        roots.append(contentsOf: externalSteamLibraryRoots())
        return deduplicatedURLs(roots)
    }

    private static func compatibilitySteamLibraryRoots(homeDirectory: URL) -> [URL] {
        let bottleParents = [
            appendingPathComponents(["Library", "Application Support", "CrossOver", "Bottles"], to: homeDirectory, isDirectory: true),
            appendingPathComponents(["Library", "Containers", "com.isaacmarovitz.Whisky", "Bottles"], to: homeDirectory, isDirectory: true),
            appendingPathComponents(["Library", "Containers", "com.franke.Whisky", "Bottles"], to: homeDirectory, isDirectory: true),
            appendingPathComponents(["Parallels"], to: homeDirectory, isDirectory: true),
            appendingPathComponents(["Library", "Parallels"], to: homeDirectory, isDirectory: true),
        ]

        var roots: [URL] = []
        for parent in bottleParents {
            for bottle in directSubdirectories(of: parent) {
                for steamPath in [
                    ["drive_c", "Program Files (x86)", "Steam"],
                    ["drive_c", "Program Files", "Steam"],
                ] {
                    let candidate = appendingPathComponents(steamPath, to: bottle, isDirectory: true)
                    if isDirectory(candidate) {
                        roots.append(candidate)
                    }
                }
            }
        }
        return deduplicatedURLs(roots)
    }

    static func externalSteamLibraryRoots(
        volumesDirectory: URL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
    ) -> [URL] {
        var roots: [URL] = []
        for volume in directSubdirectories(of: volumesDirectory) {
            if isDirectory(volume.appendingPathComponent("steamapps", isDirectory: true)) {
                roots.append(volume)
            }
            for folderName in ["SteamLibrary", "Steam", "steam"] {
                let candidate = volume.appendingPathComponent(folderName, isDirectory: true)
                if isDirectory(candidate) {
                    roots.append(candidate)
                }
            }
        }
        return deduplicatedURLs(roots)
    }

    private static func directSubdirectories(of directory: URL) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return children.compactMap { child in
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                return nil
            }
            return child.standardizedFileURL
        }
    }

    private static func parseLibraryFolders(at fileURL: URL) -> [URL] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let pattern = #""path"\s+"((?:\\.|[^"])*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        var results = matches.compactMap { match -> URL? in
            guard match.numberOfRanges > 1 else { return nil }
            return vdfPathURL(nsText.substring(with: match.range(at: 1)))
        }
        results.append(contentsOf: parseLegacyLibraryFolderPaths(in: text))
        return deduplicatedURLs(results)
    }

    private static func parseLegacyLibraryFolderPaths(in text: String) -> [URL] {
        let pattern = #"^\s*"\d+"\s+"((?:\\.|[^"])*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
        var depth = 0
        var results: [URL] = []

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineString = String(line)
            let nsLine = lineString as NSString
            if depth == 1,
               let match = regex.firstMatch(in: lineString, range: NSRange(location: 0, length: nsLine.length)),
               match.numberOfRanges > 1,
               let url = vdfPathURL(nsLine.substring(with: match.range(at: 1))) {
                results.append(url)
            }

            for character in lineString {
                if character == "{" { depth += 1 }
                if character == "}" { depth = max(0, depth - 1) }
            }
        }
        return results
    }

    private static func vdfPathURL(_ rawPath: String) -> URL? {
        let path = rawPath.replacingOccurrences(of: "\\\\", with: "\\")
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func childURL(named name: String, in directory: URL, caseInsensitive: Bool) -> URL? {
        let direct = directory.appendingPathComponent(name, isDirectory: false)
        if FileManager.default.fileExists(atPath: direct.path(percentEncoded: false)) {
            return direct
        }
        guard caseInsensitive,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)),
              let match = names.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            return nil
        }
        return directory.appendingPathComponent(match, isDirectory: false)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func appendingPathComponents(_ components: [String], to base: URL, isDirectory: Bool) -> URL {
        var url = base
        for (index, component) in components.enumerated() {
            url.appendPathComponent(component, isDirectory: isDirectory && index == components.count - 1)
        }
        return url
    }

    private static func deduplicatedURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let standardized = url.standardizedFileURL
            var key = standardized.path(percentEncoded: false)
            while key.count > 1, key.hasSuffix("/") { key.removeLast() }
            if seen.insert(key).inserted {
                result.append(standardized)
            }
        }
        return result
    }
}
