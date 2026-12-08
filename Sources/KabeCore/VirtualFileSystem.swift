import Foundation

public protocol VFSMount: Sendable {
    var mountName: String { get }
    func exists(_ normalizedPath: String) -> Bool
    func readData(_ normalizedPath: String) throws -> Data
    func listFiles(prefix: String) -> [String]
}

public protocol VirtualFileSystem: Sendable {
    func exists(_ path: String) -> Bool
    func readData(_ path: String) throws -> Data
    func readString(_ path: String) throws -> String
    func listFiles(prefix: String) -> [String]
}

public enum VFSPath {
    public static func normalize(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasPrefix("./") { s.removeFirst(2) }
        var parts: [String] = []
        for comp in s.split(separator: "/") {
            if comp == "." || comp.isEmpty { continue }
            if comp == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(comp))
            }
        }
        return parts.joined(separator: "/")
    }

    public static func strictNormalize(_ raw: String) -> String? {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasPrefix("./") { s.removeFirst(2) }

        var parts: [String] = []
        for comp in s.split(separator: "/", omittingEmptySubsequences: true) {
            if comp == "." { continue }
            if comp == ".." { return nil }
            parts.append(String(comp))
        }
        return parts.joined(separator: "/")
    }

    public static func isSafeRelativePath(_ raw: String) -> Bool {
        strictNormalize(raw) != nil
    }

    public static func stripUTF8BOM(_ data: Data) -> Data {
        if data.count >= 3, data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
            return data.dropFirst(3)
        }
        return data
    }
}

public extension VirtualFileSystem {
    /// Resolves a Wallpaper Engine asset path, falling back to `<category>/workshop/<id>/<rest>`
    /// when an asset comes from a Workshop preset or script with `__workshopId`.
    func resolveWorkshopAsset(_ rawPath: String, workshopID: String? = nil) -> String? {
        let norm = VFSPath.normalize(rawPath)
        guard !norm.isEmpty else { return nil }
        if exists(norm) { return norm }

        let categories = ["models", "materials", "shaders", "effects", "particles", "sounds", "fonts"]
        let lower = norm.lowercased()
        for category in categories {
            let prefix = "\(category)/"
            guard lower.hasPrefix(prefix) else { continue }
            let rest = String(norm.dropFirst(prefix.count))
            guard !rest.isEmpty, !rest.lowercased().hasPrefix("workshop/") else { return nil }
            if let workshopID, !workshopID.isEmpty {
                let candidate = "\(category)/workshop/\(workshopID)/\(rest)"
                if exists(candidate) { return candidate }
            }
            let suffix = "/\(rest.lowercased())"
            let workshopFiles = listFiles(prefix: "\(category)/workshop/")
            if let matched = workshopFiles.first(where: { $0.lowercased().hasSuffix(suffix) }) {
                return matched
            }
            return nil
        }
        return nil
    }
}

public final class MemoryVFSMount: VFSMount, @unchecked Sendable {
    public let mountName: String
    private let files: [String: Data]
    private let lowercaseIndex: [String: String]

    public init(name: String = "memory", files: [String: Data]) {
        self.mountName = name
        var normalized: [String: Data] = [:]
        var lower: [String: String] = [:]
        for (k, v) in files {
            let n = VFSPath.normalize(k)
            normalized[n] = v
            lower[n.lowercased()] = n
        }
        self.files = normalized
        self.lowercaseIndex = lower
    }

    public func exists(_ normalizedPath: String) -> Bool {
        if files[normalizedPath] != nil { return true }
        return lowercaseIndex[normalizedPath.lowercased()] != nil
    }

    public func readData(_ normalizedPath: String) throws -> Data {
        if let d = files[normalizedPath] { return d }
        if let key = lowercaseIndex[normalizedPath.lowercased()], let d = files[key] {
            return d
        }
        throw KabeError.fileNotFound(normalizedPath)
    }

    public func listFiles(prefix: String) -> [String] {
        let normPrefix = VFSPath.normalize(prefix).lowercased()
        if normPrefix.isEmpty { return Array(files.keys).sorted() }
        return files.keys.filter { $0.lowercased().hasPrefix(normPrefix) }.sorted()
    }
}

public final class CompositeVFS: VirtualFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var mounts: [any VFSMount]

    public init(mounts: [any VFSMount] = []) {
        self.mounts = mounts
    }

    public func addMount(_ mount: any VFSMount) {
        lock.lock()
        defer { lock.unlock() }
        mounts.append(mount)
    }

    public func prependMount(_ mount: any VFSMount) {
        lock.lock()
        defer { lock.unlock() }
        mounts.insert(mount, at: 0)
    }

    private func currentMounts() -> [any VFSMount] {
        lock.lock()
        defer { lock.unlock() }
        return mounts
    }

    public func exists(_ path: String) -> Bool {
        let norm = VFSPath.normalize(path)
        for m in currentMounts() {
            if m.exists(norm) { return true }
        }
        return false
    }

    public func readData(_ path: String) throws -> Data {
        let norm = VFSPath.normalize(path)
        for m in currentMounts() {
            if m.exists(norm) {
                return try m.readData(norm)
            }
        }
        throw KabeError.fileNotFound(norm)
    }

    public func readString(_ path: String) throws -> String {
        let data = VFSPath.stripUTF8BOM(try readData(path))
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        if let s = String(data: data, encoding: .isoLatin1) {
            return s
        }
        throw KabeError.invalidFormat("Unable to decode UTF-8 text at \(path)")
    }

    public func listFiles(prefix: String = "") -> [String] {
        var result = Set<String>()
        for m in currentMounts() {
            for f in m.listFiles(prefix: prefix) {
                result.insert(f)
            }
        }
        return result.sorted()
    }
}
