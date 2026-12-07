import Foundation

public struct DirectoryVFSMount: VFSMount {
    public let mountName: String
    public let rootURL: URL
    public let includeHiddenFiles: Bool
    public var fileCount: Int { files.count }

    private let files: [String: String]
    private let lowercaseIndex: [String: String]
    private let rootRealPath: String

    public init(rootURL: URL, mountName: String? = nil, includeHiddenFiles: Bool = true) throws {
        let standardizedRoot = rootURL.standardizedFileURL
        let rootPath = Self.fileSystemPath(standardizedRoot)
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: rootPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw KabeError.fileNotFound("Directory mount root does not exist or is not a directory: \(rootPath)")
        }

        let resolvedRootPath = Self.normalizedRealPath(standardizedRoot)
        self.mountName = mountName ?? standardizedRoot.lastPathComponent
        self.rootURL = standardizedRoot
        self.includeHiddenFiles = includeHiddenFiles
        self.rootRealPath = resolvedRootPath
        self.files = Self.scanFiles(rootURL: standardizedRoot, includeHiddenFiles: includeHiddenFiles, rootRealPath: resolvedRootPath)
        self.lowercaseIndex = Self.makeLowercaseIndex(files: self.files)
    }

    public init(directoryURL: URL, mountName: String? = nil, includeHiddenFiles: Bool = true) throws {
        try self.init(rootURL: directoryURL, mountName: mountName, includeHiddenFiles: includeHiddenFiles)
    }

    public func refreshed() throws -> DirectoryVFSMount {
        try DirectoryVFSMount(rootURL: rootURL, mountName: mountName, includeHiddenFiles: includeHiddenFiles)
    }

    public func exists(_ normalizedPath: String) -> Bool {
        guard let normalized = VFSPath.strictNormalize(normalizedPath), !normalized.isEmpty else { return false }
        if files[normalized] != nil || lowercaseIndex[normalized.lowercased()] != nil {
            return true
        }
        return resolveDynamically(normalized) != nil
    }

    public func readData(_ normalizedPath: String) throws -> Data {
        guard let relativePath = resolveFile(normalizedPath) else {
            throw KabeError.fileNotFound(normalizedPath)
        }
        let fileURL = urlForRelativePath(relativePath)
        guard Self.isRegularFileInsideRoot(fileURL, rootRealPath: rootRealPath) else {
            throw KabeError.fileNotFound(normalizedPath)
        }
        do {
            return try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw KabeError.ioError("Unable to read \(normalizedPath): \(error.localizedDescription)")
        }
    }

    public func listFiles(prefix: String) -> [String] {
        let normPrefix = VFSPath.normalize(prefix).lowercased()
        if normPrefix.isEmpty { return files.keys.sorted() }
        return files.keys.filter { $0.lowercased().hasPrefix(normPrefix) }.sorted()
    }

    private func resolveFile(_ rawPath: String) -> String? {
        guard let normalized = VFSPath.strictNormalize(rawPath), !normalized.isEmpty else { return nil }

        let candidate: String?
        if files[normalized] != nil {
            candidate = normalized
        } else if let indexed = lowercaseIndex[normalized.lowercased()] {
            candidate = indexed
        } else {
            candidate = resolveDynamically(normalized)
        }

        guard let relativePath = candidate else { return nil }
        let fileURL = urlForRelativePath(relativePath)
        guard Self.isRegularFileInsideRoot(fileURL, rootRealPath: rootRealPath) else { return nil }
        return relativePath
    }

    private func resolveDynamically(_ normalizedPath: String) -> String? {
        var currentURL = rootURL
        var resolvedComponents: [String] = []

        for component in normalizedPath.split(separator: "/").map(String.init) {
            let directURL = currentURL.appendingPathComponent(component, isDirectory: false)
            let actualComponent: String
            if Self.isFilesystemObjectInsideRoot(directURL, rootRealPath: rootRealPath) {
                actualComponent = component
                currentURL = directURL
            } else {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: Self.fileSystemPath(currentURL)),
                      let match = names.first(where: { $0.caseInsensitiveCompare(component) == .orderedSame }) else {
                    return nil
                }
                actualComponent = match
                currentURL = currentURL.appendingPathComponent(match, isDirectory: false)
                guard Self.isFilesystemObjectInsideRoot(currentURL, rootRealPath: rootRealPath) else { return nil }
            }
            resolvedComponents.append(actualComponent)
        }

        return resolvedComponents.isEmpty ? nil : resolvedComponents.joined(separator: "/")
    }

    private func urlForRelativePath(_ relativePath: String) -> URL {
        var url = rootURL
        for component in relativePath.split(separator: "/").map(String.init) {
            url.appendPathComponent(component, isDirectory: false)
        }
        return url
    }

    private static func scanFiles(rootURL: URL, includeHiddenFiles: Bool, rootRealPath: String) -> [String: String] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return [:]
        }

        var result: [String: String] = [:]
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }

            if !includeHiddenFiles, fileURL.lastPathComponent.hasPrefix(".") {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }

            var isRegularFile = values.isRegularFile == true
            if values.isSymbolicLink == true {
                let resolvedURL = fileURL.resolvingSymlinksInPath()
                guard pathIsInsideRoot(fileSystemPath(resolvedURL), rootRealPath: rootRealPath),
                      let targetValues = try? resolvedURL.resourceValues(forKeys: keys) else {
                    continue
                }
                isRegularFile = targetValues.isRegularFile == true
            }

            guard isRegularFile,
                  let relativePath = relativePath(of: fileURL, under: rootURL),
                  let normalized = VFSPath.strictNormalize(relativePath),
                  !normalized.isEmpty else {
                continue
            }
            result[normalized] = normalized
        }
        return result
    }

    private static func makeLowercaseIndex(files: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in files.keys.sorted() {
            let lowercaseKey = key.lowercased()
            if result[lowercaseKey] == nil {
                result[lowercaseKey] = key
            }
        }
        return result
    }

    private static func isFilesystemObjectInsideRoot(_ url: URL, rootRealPath: String) -> Bool {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: fileSystemPath(url), isDirectory: &isDirectory) else { return false }
        return pathIsInsideRoot(normalizedRealPath(url), rootRealPath: rootRealPath)
    }

    private static func isRegularFileInsideRoot(_ url: URL, rootRealPath: String) -> Bool {
        guard isFilesystemObjectInsideRoot(url, rootRealPath: rootRealPath) else { return false }
        let resolvedURL = url.resolvingSymlinksInPath()
        guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]) else { return false }
        return values.isRegularFile == true
    }

    private static func pathIsInsideRoot(_ candidatePath: String, rootRealPath: String) -> Bool {
        if rootRealPath == "/" { return candidatePath.hasPrefix("/") }
        return candidatePath.hasPrefix(rootRealPath + "/")
    }

    private static func relativePath(of url: URL, under rootURL: URL) -> String? {
        let rootPath = fileSystemPath(rootURL.standardizedFileURL)
        let filePath = fileSystemPath(url.standardizedFileURL)
        if rootPath == "/" {
            guard filePath.hasPrefix("/"), filePath.count > 1 else { return nil }
            return String(filePath.dropFirst())
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return nil }
        return String(filePath.dropFirst(prefix.count))
    }

    private static func normalizedRealPath(_ url: URL) -> String {
        let inputPath = fileSystemPath(url.standardizedFileURL)
        var path: String
        if let resolved = realpath(inputPath, nil) {
            path = String(cString: resolved)
            free(resolved)
        } else {
            path = fileSystemPath(url.resolvingSymlinksInPath().standardizedFileURL)
        }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func fileSystemPath(_ url: URL) -> String {
        url.path(percentEncoded: false)
    }
}
