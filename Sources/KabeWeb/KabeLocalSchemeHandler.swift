import Foundation
import KabeCore
import WebKit

/// Serves wallpaper resources through `kabe-local://wallpaper/...` so web wallpapers never
/// depend on `file://` semantics (and therefore do not hit file-origin CORS failures).
///
/// The handler accepts either a `VirtualFileSystem` or a real directory. Directory-backed
/// wallpapers are still served through `DirectoryVFSMount`, whose real-path checks prevent
/// symlink escapes in addition to the strict request-path normalization performed here.
public final class KabeLocalSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    nonisolated public static let scheme = "kabe-local"
    nonisolated public static let wallpaperHost = "wallpaper"
    nonisolated public static let defaultEntryFile = "index.html"

    private let vfs: any VirtualFileSystem
    private let lock = NSLock()
    private var activeTasks = Set<ObjectIdentifier>()

    public init(vfs: any VirtualFileSystem) {
        self.vfs = vfs
        super.init()
    }

    public init(directoryURL: URL) throws {
        self.vfs = CompositeVFS(mounts: [try DirectoryVFSMount(rootURL: directoryURL)])
        super.init()
    }

    public convenience init(mount: any VFSMount) {
        self.init(vfs: CompositeVFS(mounts: [mount]))
    }

    nonisolated public func containsResource(_ rawPath: String) -> Bool {
        guard let normalized = Self.normalizedResourcePath(rawPath) else { return false }
        return vfs.exists(normalized)
    }

    /// Returns a canonical URL for a normalized wallpaper-relative resource path.
    nonisolated public static func url(forResourcePath rawPath: String) -> URL? {
        guard let normalized = normalizedResourcePath(rawPath, defaultToIndex: false) else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = wallpaperHost
        components.path = "/" + normalized
        return components.url
    }

    /// Strictly normalizes a request path. Unlike `VFSPath.normalize`, this function never
    /// collapses `..`; it rejects it so URL-encoded or backslash traversal cannot escape the root.
    nonisolated public static func normalizedResourcePath(_ rawPath: String, defaultToIndex: Bool = true) -> String? {
        var path = rawPath.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("/") { path.removeFirst() }
        if path.isEmpty, defaultToIndex {
            path = defaultEntryFile
        }
        guard !path.contains("\0"),
              let normalized = VFSPath.strictNormalize(path),
              !normalized.isEmpty else {
            return nil
        }
        return normalized
    }

    /// MIME table covering the asset types commonly embedded in Wallpaper Engine web wallpapers.
    nonisolated public static func mimeType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm", "xhtml": return "text/html"
        case "js", "mjs", "cjs": return "text/javascript"
        case "css": return "text/css"
        case "json", "map": return "application/json"
        case "wasm": return "application/wasm"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg", "jfif", "pjpeg", "pjp": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "bmp": return "image/bmp"
        case "ico", "cur": return "image/x-icon"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "mp3": return "audio/mpeg"
        case "ogg", "oga": return "audio/ogg"
        case "opus": return "audio/opus"
        case "wav": return "audio/wav"
        case "flac": return "audio/flac"
        case "aac": return "audio/aac"
        case "m4a": return "audio/mp4"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "xml": return "application/xml"
        case "txt", "log", "md": return "text/plain"
        case "csv": return "text/csv"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "glsl", "vert", "frag", "shader", "hlsl": return "text/plain"
        case "bin", "dat": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        markTask(taskID, active: true)
        defer { markTask(taskID, active: false) }

        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, taskID: taskID, statusCode: 400, message: "Missing request URL")
            return
        }
        guard url.scheme?.lowercased() == Self.scheme,
              url.host?.lowercased() == Self.wallpaperHost else {
            fail(urlSchemeTask, taskID: taskID, statusCode: 403, message: "Unsupported kabe-local URL")
            return
        }
        guard let resourcePath = Self.normalizedResourcePath(url.path(percentEncoded: false)) else {
            fail(urlSchemeTask, taskID: taskID, statusCode: 403, message: "Unsafe resource path")
            return
        }

        let data: Data
        do {
            data = try vfs.readData(resourcePath)
        } catch {
            fail(urlSchemeTask, taskID: taskID, statusCode: 404, message: "Resource not found")
            return
        }

        let rangeResult = Self.parseRangeHeader(
            urlSchemeTask.request.value(forHTTPHeaderField: "Range"),
            contentLength: data.count
        )

        switch rangeResult {
        case .invalid:
            let headers: [String: String] = [
                "Content-Range": "bytes */\(data.count)",
                "Accept-Ranges": "bytes",
                "Access-Control-Allow-Origin": "*",
            ]
            guard isTaskActive(taskID) else { return }
            if let response = makeResponse(url: url, path: resourcePath, statusCode: 416, contentLength: 0, headers: headers) {
                urlSchemeTask.didReceive(response)
                finishIfActive(urlSchemeTask, taskID: taskID)
            }
        case .satisfiable(let range):
            guard isTaskActive(taskID) else { return }
            let slice = data.subdata(in: range)
            var headers = baseHeaders()
            if range.lowerBound != 0 || range.upperBound != data.count {
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)"
            }
            let statusCode = range.lowerBound == 0 && range.upperBound == data.count ? 200 : 206
            guard let response = makeResponse(
                url: url,
                path: resourcePath,
                statusCode: statusCode,
                contentLength: slice.count,
                headers: headers
            ) else {
                fail(urlSchemeTask, taskID: taskID, statusCode: 500, message: "Unable to create response")
                return
            }
            urlSchemeTask.didReceive(response)
            guard isTaskActive(taskID) else { return }
            if !slice.isEmpty {
                urlSchemeTask.didReceive(slice)
            }
            finishIfActive(urlSchemeTask, taskID: taskID)
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        markTask(taskID, active: false)
    }

    enum RangeParseResult: Equatable {
        case satisfiable(Range<Int>)
        case invalid
    }

    /// Parses a single HTTP byte range. Multiple ranges are deliberately rejected because a
    /// multipart/byteranges response would complicate streaming and is not needed by WKWebView.
    nonisolated static func parseRangeHeader(_ header: String?, contentLength: Int) -> RangeParseResult {
        guard contentLength >= 0 else { return .invalid }
        guard let header, !header.isEmpty else {
            return .satisfiable(0..<contentLength)
        }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .invalid }
        let spec = String(trimmed.dropFirst(6))
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return .invalid }

        let startPart = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let endPart = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)

        let start: Int
        let endInclusive: Int
        if startPart.isEmpty {
            // Suffix range: bytes=-N means the last N bytes (or the whole body when N is larger).
            guard let suffixLength = Int(endPart), suffixLength > 0, contentLength > 0 else { return .invalid }
            let byteCount = min(suffixLength, contentLength)
            start = contentLength - byteCount
            endInclusive = contentLength - 1
        } else {
            guard let parsedStart = Int(startPart), parsedStart >= 0 else { return .invalid }
            start = parsedStart
            if endPart.isEmpty {
                endInclusive = contentLength - 1
            } else {
                guard let parsedEnd = Int(endPart), parsedEnd >= parsedStart else { return .invalid }
                endInclusive = min(parsedEnd, contentLength - 1)
            }
        }

        guard contentLength > 0, start < contentLength, endInclusive >= start else { return .invalid }
        return .satisfiable(start..<(endInclusive + 1))
    }

    private func baseHeaders() -> [String: String] {
        [
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
            "Cache-Control": "no-cache",
        ]
    }

    private func makeResponse(
        url: URL,
        path: String,
        statusCode: Int,
        contentLength: Int,
        headers: [String: String]
    ) -> URLResponse? {
        var allHeaders = baseHeaders()
        for (key, value) in headers { allHeaders[key] = value }
        allHeaders["Content-Type"] = Self.mimeType(forPath: path)
        allHeaders["Content-Length"] = String(contentLength)
        return HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: allHeaders
        ) ?? URLResponse(
            url: url,
            mimeType: Self.mimeType(forPath: path),
            expectedContentLength: contentLength,
            textEncodingName: Self.mimeType(forPath: path).hasPrefix("text/") ? "utf-8" : nil
        )
    }

    private func fail(_ task: any WKURLSchemeTask, taskID: ObjectIdentifier, statusCode: Int, message: String) {
        guard isTaskActive(taskID), let url = task.request.url else { return }
        let body = Data(message.utf8)
        let headers: [String: String] = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": String(body.count),
            "Access-Control-Allow-Origin": "*",
        ]
        if let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) {
            task.didReceive(response)
            guard isTaskActive(taskID) else { return }
            task.didReceive(body)
            finishIfActive(task, taskID: taskID)
        }
    }

    private func finishIfActive(_ task: any WKURLSchemeTask, taskID: ObjectIdentifier) {
        guard isTaskActive(taskID) else { return }
        task.didFinish()
    }

    private func markTask(_ taskID: ObjectIdentifier, active: Bool) {
        lock.lock()
        if active {
            activeTasks.insert(taskID)
        } else {
            activeTasks.remove(taskID)
        }
        lock.unlock()
    }

    private func isTaskActive(_ taskID: ObjectIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeTasks.contains(taskID)
    }
}
