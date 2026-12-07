import Foundation

public struct PackageEntry: Codable, Sendable, Equatable {
    public var path: String
    public var offset: UInt32
    public var length: UInt32

    public init(path: String, offset: UInt32, length: UInt32) {
        self.path = path
        self.offset = offset
        self.length = length
    }
}

public struct PackageArchive: VFSMount {
    public static let maximumEntryCount = 1_000_000
    public static let maximumPathByteCount = 32 * 1024
    public static let maximumMagicByteCount = 64

    public let mountName: String
    public let version: String
    public let entries: [PackageEntry]
    public let dataStartOffset: Int

    private let archiveData: Data
    private let exactIndex: [String: Int]
    private let lowercaseIndex: [String: Int]

    public init(data: Data, mountName: String = "package") throws {
        var reader = PackageBinaryReader(data: data)
        let magic = try reader.readLengthPrefixedString(
            maximumLength: Self.maximumMagicByteCount,
            label: "package magic"
        )
        guard PackageFormat.isValidMagic(magic) else {
            throw KabeError.unsupportedVersion("Unsupported package magic '\(magic)'")
        }

        let rawEntryCount = try reader.readUInt32(label: "entry count")
        guard rawEntryCount <= UInt32(Self.maximumEntryCount) else {
            throw KabeError.resourceLimitExceeded("Package declares \(rawEntryCount) entries")
        }

        var parsedEntries: [PackageEntry] = []
        parsedEntries.reserveCapacity(Int(rawEntryCount))
        for index in 0..<Int(rawEntryCount) {
            let rawPath = try reader.readLengthPrefixedString(
                maximumLength: Self.maximumPathByteCount,
                label: "entry \(index) path"
            )
            guard let path = PackageFormat.normalizedEntryPath(rawPath) else {
                throw KabeError.corruptedData("Unsafe or empty package entry path at index \(index)")
            }
            let offset = try reader.readUInt32(label: "entry \(index) offset")
            let length = try reader.readUInt32(label: "entry \(index) length")
            parsedEntries.append(PackageEntry(path: path, offset: offset, length: length))
        }

        let dataStartOffset = reader.offset
        guard dataStartOffset <= data.count else {
            throw KabeError.corruptedData("Package payload starts beyond end of file")
        }
        let payloadByteCount = UInt64(data.count - dataStartOffset)
        for entry in parsedEntries {
            let end = UInt64(entry.offset) + UInt64(entry.length)
            guard UInt64(entry.offset) <= payloadByteCount, end <= payloadByteCount else {
                throw KabeError.corruptedData(
                    "Entry '\(entry.path)' points outside payload (offset \(entry.offset), length \(entry.length), payload \(payloadByteCount))"
                )
            }
        }

        var exact: [String: Int] = [:]
        var lowercase: [String: Int] = [:]
        for (index, entry) in parsedEntries.enumerated() {
            if exact[entry.path] == nil { exact[entry.path] = index }
            let lowercasePath = entry.path.lowercased()
            if lowercase[lowercasePath] == nil { lowercase[lowercasePath] = index }
        }

        self.mountName = mountName
        self.version = magic
        self.entries = parsedEntries
        self.dataStartOffset = dataStartOffset
        self.archiveData = data
        self.exactIndex = exact
        self.lowercaseIndex = lowercase
    }

    public init(contentsOf url: URL, mountName: String? = nil) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw KabeError.ioError("Unable to open package \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
        try self.init(data: data, mountName: mountName ?? url.lastPathComponent)
    }

    public init(url: URL, mountName: String? = nil) throws {
        try self.init(contentsOf: url, mountName: mountName)
    }

    public func exists(_ normalizedPath: String) -> Bool {
        entryIndex(for: normalizedPath) != nil
    }

    public func readData(_ normalizedPath: String) throws -> Data {
        guard let index = entryIndex(for: normalizedPath) else {
            throw KabeError.fileNotFound(normalizedPath)
        }
        return payloadData(for: entries[index])
    }

    public func listFiles(prefix: String) -> [String] {
        let normPrefix = VFSPath.normalize(prefix).lowercased()
        if normPrefix.isEmpty { return entries.map(\.path).sorted() }
        return entries.map(\.path).filter { $0.lowercased().hasPrefix(normPrefix) }.sorted()
    }

    public func entry(named path: String) -> PackageEntry? {
        guard let index = entryIndex(for: path) else { return nil }
        return entries[index]
    }

    @discardableResult
    public func extractAll(to directoryURL: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let outputRootRealPath = Self.realPath(for: directoryURL)
        var writtenURLs: [URL] = []
        writtenURLs.reserveCapacity(entries.count)

        for entry in entries {
            guard VFSPath.strictNormalize(entry.path) != nil else {
                throw KabeError.corruptedData("Refusing to extract unsafe path '\(entry.path)'")
            }
            var outputURL = directoryURL
            for component in entry.path.split(separator: "/").map(String.init) {
                outputURL.appendPathComponent(component, isDirectory: false)
            }
            let parentURL = outputURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true
            )
            let parentRealPath = Self.realPath(for: parentURL)
            guard Self.path(parentRealPath, isInsideOrEqualTo: outputRootRealPath) else {
                throw KabeError.corruptedData("Refusing to extract '\(entry.path)' through a symlink outside the output directory")
            }
            do {
                try payloadData(for: entry).write(to: outputURL, options: .atomic)
            } catch {
                throw KabeError.ioError("Unable to extract '\(entry.path)': \(error.localizedDescription)")
            }
            writtenURLs.append(outputURL)
        }
        return writtenURLs
    }

    private func entryIndex(for rawPath: String) -> Int? {
        guard let normalized = VFSPath.strictNormalize(rawPath), !normalized.isEmpty else { return nil }
        if let index = exactIndex[normalized] { return index }
        return lowercaseIndex[normalized.lowercased()]
    }

    private func payloadData(for entry: PackageEntry) -> Data {
        let startOffset = dataStartOffset + Int(entry.offset)
        let endOffset = startOffset + Int(entry.length)
        let start = archiveData.index(archiveData.startIndex, offsetBy: startOffset)
        let end = archiveData.index(archiveData.startIndex, offsetBy: endOffset)
        return archiveData[start..<end]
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
}

public enum PackageWriter {
    public static func write(files: [String: Data], version: String = "PKGV0002") throws -> Data {
        let orderedEntries = files.sorted { $0.key < $1.key }.map { (path: $0.key, data: $0.value) }
        return try write(entries: orderedEntries, version: version)
    }

    public static func packageData(files: [String: Data], version: String = "PKGV0002") throws -> Data {
        try write(files: files, version: version)
    }

    public static func write(entries: [(path: String, data: Data)], version: String = "PKGV0002") throws -> Data {
        guard PackageFormat.isValidMagic(version) else {
            throw KabeError.invalidFormat("Invalid package magic '\(version)'")
        }
        guard entries.count <= Int(UInt32.max) else {
            throw KabeError.resourceLimitExceeded("Too many package entries")
        }

        var payload = Data()
        var serializedEntries: [(path: String, offset: UInt32, length: UInt32)] = []
        var seenLowercasePaths = Set<String>()
        serializedEntries.reserveCapacity(entries.count)

        for input in entries {
            guard let path = PackageFormat.normalizedEntryPath(input.path) else {
                throw KabeError.invalidFormat("Unsafe or empty package entry path '\(input.path)'")
            }
            guard path.utf8.count <= PackageArchive.maximumPathByteCount else {
                throw KabeError.resourceLimitExceeded("Package entry path is too long: '\(path)'")
            }
            let lowercasePath = path.lowercased()
            guard seenLowercasePaths.insert(lowercasePath).inserted else {
                throw KabeError.invalidFormat("Duplicate package entry path differing only by case: '\(path)'")
            }
            guard UInt64(input.data.count) <= UInt64(UInt32.max) else {
                throw KabeError.resourceLimitExceeded("Package entry '\(path)' exceeds UInt32 length")
            }
            let newPayloadCount = UInt64(payload.count) + UInt64(input.data.count)
            guard newPayloadCount <= UInt64(UInt32.max) else {
                throw KabeError.resourceLimitExceeded("Package payload exceeds UInt32 offset range")
            }

            serializedEntries.append((path: path, offset: UInt32(payload.count), length: UInt32(input.data.count)))
            payload.append(input.data)
        }

        var output = Data()
        try appendLengthPrefixedString(version, to: &output)
        appendUInt32LE(UInt32(serializedEntries.count), to: &output)
        for entry in serializedEntries {
            try appendLengthPrefixedString(entry.path, to: &output)
            appendUInt32LE(entry.offset, to: &output)
            appendUInt32LE(entry.length, to: &output)
        }
        output.append(payload)
        return output
    }

    public static func write(files: [String: Data], to url: URL, version: String = "PKGV0002") throws {
        let data = try write(files: files, version: version)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw KabeError.ioError("Unable to write package \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }

    private static func appendLengthPrefixedString(_ string: String, to data: inout Data) throws {
        let utf8 = Data(string.utf8)
        guard utf8.count <= Int(Int32.max) else {
            throw KabeError.resourceLimitExceeded("Length-prefixed string exceeds Int32 range")
        }
        appendUInt32LE(UInt32(utf8.count), to: &data)
        data.append(utf8)
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [
            UInt8(value & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 24) & 0xff),
        ])
    }
}

private enum PackageFormat {
    static func isValidMagic(_ magic: String) -> Bool {
        guard magic.count >= 5, magic.count <= 32,
              magic.hasPrefix("PKGV") || magic.hasPrefix("PKGM") else {
            return false
        }
        let suffix = magic.dropFirst(4)
        return !suffix.isEmpty && suffix.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    static func normalizedEntryPath(_ rawPath: String) -> String? {
        guard let normalized = VFSPath.strictNormalize(rawPath),
              !normalized.isEmpty,
              !normalized.contains("\0") else {
            return nil
        }
        return normalized
    }
}

private struct PackageBinaryReader {
    let data: Data
    private(set) var offset = 0

    var remaining: Int { max(0, data.count - offset) }

    mutating func readUInt32(label: String) throws -> UInt32 {
        let bytes = try readBytes(count: 4, label: label)
        var value: UInt32 = 0
        for (index, byte) in bytes.enumerated() {
            value |= UInt32(byte) << UInt32(index * 8)
        }
        return value
    }

    mutating func readLengthPrefixedString(maximumLength: Int, label: String) throws -> String {
        let rawLength = try readUInt32(label: "\(label) length")
        guard rawLength <= UInt32(maximumLength) else {
            throw KabeError.corruptedData("\(label) length \(rawLength) exceeds limit \(maximumLength)")
        }
        let bytes = try readBytes(count: Int(rawLength), label: label)
        guard let string = String(data: bytes, encoding: .utf8) else {
            throw KabeError.corruptedData("\(label) is not valid UTF-8")
        }
        return string
    }

    mutating func readBytes(count: Int, label: String) throws -> Data {
        guard count >= 0, count <= remaining else {
            throw KabeError.corruptedData("Unexpected end of package while reading \(label)")
        }
        let start = data.index(data.startIndex, offsetBy: offset)
        let end = data.index(data.startIndex, offsetBy: offset + count)
        offset += count
        return data[start..<end]
    }
}
