import AppKit
import Foundation
import ImageIO
import KabeCore
import Observation

public actor RemoteThumbnailCache {
    public static let shared = RemoteThumbnailCache()

    private var cache: [URL: CGImage] = [:]
    private var order: [URL] = []
    private var inFlight: [URL: Task<CGImage?, Never>] = [:]
    private let maxEntries = 300

    public func image(for url: URL, maxPixelSize: Int = 560) async -> CGImage? {
        if let existing = cache[url] {
            return existing
        }
        if let existingTask = inFlight[url] {
            return await existingTask.value
        }

        let task = Task<CGImage?, Never> {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await URLSession.shared.data(for: request) else {
                return nil
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        inFlight[url] = task
        let decoded = await task.value
        inFlight.removeValue(forKey: url)

        if let decoded {
            if order.count >= maxEntries {
                let evicted = order.removeFirst()
                cache.removeValue(forKey: evicted)
            }
            order.append(url)
            cache[url] = decoded
        }
        return decoded
    }
}

public enum WorkshopDownloadPhase: Equatable, Sendable {
    case downloading(progress: Double?, status: String)
    case completed
    case failed(message: String, needsAuth: Bool)

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

@MainActor
@Observable
public final class SteamWorkshopStore: @unchecked Sendable {
    public static let depotDownloaderReleaseVersion = "DepotDownloader_3.4.0"

    // MARK: - Browse State
    public var draftSearchText: String = ""
    public var submittedSearchText: String = ""
    public var typeFilter: SteamWorkshopTypeFilter = .all
    public var sort: SteamWorkshopSort = .trending
    public var currentPage: Int = 1
    public var totalPages: Int = 1
    public var totalCount: Int = 0
    public var items: [SteamWorkshopCatalogItem] = []
    public var isLoading: Bool = false
    public var loadError: String?
    public var hasLoadedOnce: Bool = false

    // MARK: - Account & Engine State
    public var steamUsername: String {
        didSet {
            let trimmed = steamUsername.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: Self.usernameDefaultsKey)
        }
    }
    public var depotDownloaderURL: URL?
    public var hasCachedSteamSession: Bool = false
    public var isInstallingEngine: Bool = false
    public var engineInstallError: String?
    public var pendingDownloadAfterAuth: SteamWorkshopCatalogItem?
    public var lastLoginLaunchMessage: String?

    // MARK: - Active Downloads
    public var downloadsByID: [String: WorkshopDownloadPhase] = [:]

    private static let usernameDefaultsKey = "kabe.steamUsername"
    private let service = SteamWorkshopService()
    @ObservationIgnored private var browseTask: Task<Void, Never>?
    @ObservationIgnored private var activeProcesses: [String: Process] = [:]

    public init() {
        self.steamUsername = UserDefaults.standard.string(forKey: Self.usernameDefaultsKey) ?? ""
        refreshEngineAndSessionState()
    }

    deinit {
        browseTask?.cancel()
        activeProcesses.values.forEach { $0.terminate() }
    }

    public var trimmedUsername: String {
        steamUsername.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static var toolsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Kabe", isDirectory: true)
            .appendingPathComponent("Tools", isDirectory: true)
    }

    public static var managedDepotDownloaderURL: URL {
        toolsDirectory.appendingPathComponent("DepotDownloader", isDirectory: false)
    }

    public var isReadyForOneClickDownload: Bool {
        depotDownloaderURL != nil && !trimmedUsername.isEmpty && hasCachedSteamSession
    }

    public func refreshEngineAndSessionState() {
        depotDownloaderURL = Self.locateDepotDownloader()
        hasCachedSteamSession = Self.detectCachedSession()
    }

    // MARK: - Browsing

    public func ensureInitialLoad() {
        guard !hasLoadedOnce, !isLoading else { return }
        loadPage(1)
    }

    public func submitSearch() {
        submittedSearchText = draftSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        loadPage(1)
    }

    public func clearSearch() {
        draftSearchText = ""
        submittedSearchText = ""
        loadPage(1)
    }

    public func selectTypeFilter(_ filter: SteamWorkshopTypeFilter) {
        guard typeFilter != filter else { return }
        typeFilter = filter
        loadPage(1)
    }

    public func selectSort(_ newSort: SteamWorkshopSort) {
        guard sort != newSort else { return }
        sort = newSort
        loadPage(1)
    }

    public func loadPage(_ page: Int) {
        browseTask?.cancel()
        let targetPage = max(1, page)
        let query = SteamWorkshopQuery(
            searchText: submittedSearchText,
            typeFilter: typeFilter,
            sort: sort,
            page: targetPage
        )
        isLoading = true
        loadError = nil

        browseTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.service.fetchPage(query)
                try Task.checkCancellation()
                self.items = result.items
                self.currentPage = result.currentPage
                self.totalPages = result.totalPages
                self.totalCount = result.totalCount
                self.hasLoadedOnce = true
                self.isLoading = false
            } catch is CancellationError {
                // Superseded by newer query.
            } catch {
                self.loadError = error.localizedDescription
                self.isLoading = false
            }
        }
    }

    // MARK: - Native Engine Setup (ARM64 / x64 DepotDownloader)

    public func installNativeDownloaderEngine() async {
        guard !isInstallingEngine else { return }
        isInstallingEngine = true
        engineInstallError = nil

        #if arch(arm64)
        let assetName = "DepotDownloader-macos-arm64.zip"
        #else
        let assetName = "DepotDownloader-macos-x64.zip"
        #endif

        guard let downloadURL = URL(
            string: "https://github.com/SteamRE/DepotDownloader/releases/download/\(Self.depotDownloaderReleaseVersion)/\(assetName)"
        ) else {
            engineInstallError = "下载地址无效"
            isInstallingEngine = false
            return
        }

        do {
            try FileManager.default.createDirectory(at: Self.toolsDirectory, withIntermediateDirectories: true)
            let (tempZipURL, response) = try await URLSession.shared.download(from: downloadURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "KabeWorkshop", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "下载失败 (HTTP \(http.statusCode))",
                ])
            }

            let destinationDir = Self.toolsDirectory
            try await Task.detached(priority: .userInitiated) {
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                unzip.arguments = ["-o", tempZipURL.path(percentEncoded: false), "-d", destinationDir.path(percentEncoded: false)]
                try unzip.run()
                unzip.waitUntilExit()
                guard unzip.terminationStatus == 0 else {
                    throw NSError(domain: "KabeWorkshop", code: Int(unzip.terminationStatus), userInfo: [
                        NSLocalizedDescriptionKey: "解压 DepotDownloader 失败",
                    ])
                }
                let binaryPath = destinationDir.appendingPathComponent("DepotDownloader").path(percentEncoded: false)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryPath)
                try? FileManager.default.removeItem(at: tempZipURL)
            }.value

            refreshEngineAndSessionState()
        } catch {
            engineInstallError = error.localizedDescription
        }
        isInstallingEngine = false
    }

    // MARK: - Interactive Terminal Login (Zero Password Storage)

    public func terminalLoginCommand(useQRCode: Bool = false) -> String {
        let binPath = Self.shellEscaped((depotDownloaderURL ?? Self.managedDepotDownloaderURL).path(percentEncoded: false))
        let dirPath = Self.shellEscaped(Self.toolsDirectory.path(percentEncoded: false))
        let loginArgs: String
        if useQRCode {
            loginArgs = "-qr -remember-password"
        } else if !trimmedUsername.isEmpty {
            loginArgs = "-username \(Self.shellEscaped(trimmedUsername)) -remember-password"
        } else {
            loginArgs = "-qr -remember-password"
        }
        return "cd \(dirPath) && \(binPath) -app 431960 -os windows -manifest-only \(loginArgs)"
    }

    public func openTerminalForSteamLogin(useQRCode: Bool = false) {
        guard depotDownloaderURL != nil else {
            lastLoginLaunchMessage = "请先点击上方「一键安装」获取下载引擎"
            return
        }

        do {
            try FileManager.default.createDirectory(at: Self.toolsDirectory, withIntermediateDirectories: true)
            let scriptURL = Self.toolsDirectory.appendingPathComponent("steam-login.command", isDirectory: false)
            let cmd = terminalLoginCommand(useQRCode: useQRCode)
            let scriptContent = """
            #!/bin/zsh
            clear
            echo "============================================================"
            echo "  Kabe Steam 创意工坊登录授权（仅缓存官方令牌，不保存密码）"
            echo "============================================================"
            echo ""
            \(cmd)
            RC=$?
            echo ""
            if [ $RC -eq 0 ]; then
              echo "✅ 登录授权成功！请回到 Kabe 点击「刷新状态」或直接下载壁纸。"
            else
              echo "⚠️ 登录未完成（退出码 $RC），可以按回车重新运行或检查账号/令牌。"
            fi
            echo ""
            read -k 1 "?按任意键关闭此终端窗口..."
            """
            try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path(percentEncoded: false))

            let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            if FileManager.default.fileExists(atPath: terminalURL.path(percentEncoded: false)) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: config) { [weak self] _, error in
                    Task { @MainActor [weak self] in
                        if let error {
                            self?.lastLoginLaunchMessage = "打开终端失败：\(error.localizedDescription)，请点右侧复制命令手动运行"
                        } else {
                            self?.lastLoginLaunchMessage = "已打开「终端」，完成登录后点下方「刷新状态」即可"
                        }
                    }
                }
            } else {
                NSWorkspace.shared.open(scriptURL)
                lastLoginLaunchMessage = "已打开「终端」，完成登录后点下方「刷新状态」即可"
            }
        } catch {
            lastLoginLaunchMessage = "无法创建登录脚本：\(error.localizedDescription)"
        }
    }

    // MARK: - Download & Auto-Apply

    public func downloadAndApply(
        item: SteamWorkshopCatalogItem,
        appState: KabeAppState
    ) {
        if case .downloading = downloadsByID[item.id] {
            return
        }

        refreshEngineAndSessionState()
        guard let executableURL = depotDownloaderURL else {
            pendingDownloadAfterAuth = item
            appState.presentSteamAccountSheet()
            return
        }

        guard !trimmedUsername.isEmpty else {
            pendingDownloadAfterAuth = item
            appState.presentSteamAccountSheet()
            return
        }

        let targetRoot = WorkshopScanner.defaultKabeWorkshopsDirectory()
        let destinationDir = targetRoot.appendingPathComponent(item.id, isDirectory: true)
        let username = trimmedUsername
        downloadsByID[item.id] = .downloading(progress: nil, status: "连接 Steam…")

        Task { [weak self] in
            guard let self else { return }
            let result = await self.runWorkshopDownload(
                executableURL: executableURL,
                workshopID: item.id,
                username: username,
                destinationDir: destinationDir
            )
            self.refreshEngineAndSessionState()

            switch result {
            case .success:
                self.downloadsByID[item.id] = .completed
                await appState.scanLibrary()
                if let installed = appState.items.first(where: { $0.id == item.id }) {
                    appState.selectItem(installed, openInspector: false)
                    appState.applyWallpaper(installed, toDisplay: nil)
                } else if let directItem = try? WorkshopScanner(workshopRoots: [destinationDir]).scanItem(at: destinationDir) {
                    await appState.importFolder(url: directItem.directoryURL)
                    appState.applyWallpaper(directItem, toDisplay: nil)
                } else {
                    self.downloadsByID[item.id] = .failed(
                        message: "已下载但未找到 project.json",
                        needsAuth: false
                    )
                }
            case .failure(let error):
                if error.needsAuth {
                    self.pendingDownloadAfterAuth = item
                    appState.presentSteamAccountSheet()
                }
                self.downloadsByID[item.id] = .failed(
                    message: error.message,
                    needsAuth: error.needsAuth
                )
            }
        }
    }

    public func cancelDownload(for workshopID: String) {
        activeProcesses[workshopID]?.terminate()
        activeProcesses.removeValue(forKey: workshopID)
        downloadsByID.removeValue(forKey: workshopID)
    }

    private struct DownloadFailure: Error {
        let message: String
        let needsAuth: Bool
    }

    private final class LockedOutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""

        func append(_ chunk: String) {
            lock.lock()
            text += chunk
            if text.count > 16_000 {
                text = String(text.suffix(12_000))
            }
            lock.unlock()
        }

        func snapshot() -> String {
            lock.lock()
            let copy = text
            lock.unlock()
            return copy
        }
    }

    private func runWorkshopDownload(
        executableURL: URL,
        workshopID: String,
        username: String,
        destinationDir: URL
    ) async -> Result<Void, DownloadFailure> {
        do {
            try FileManager.default.createDirectory(at: Self.toolsDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        } catch {
            return .failure(DownloadFailure(message: "无法创建目录：\(error.localizedDescription)", needsAuth: false))
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            let outputPipe = Pipe()
            let nullInput = FileHandle(forReadingAtPath: "/dev/null")

            process.executableURL = executableURL
            process.currentDirectoryURL = Self.toolsDirectory
            let uniqueLoginID = String(UInt32.random(in: 10_000...2_000_000_000))
            process.arguments = [
                "-app", SteamWorkshopService.wallpaperEngineAppID,
                "-pubfile", workshopID,
                "-username", username,
                "-remember-password",
                "-loginid", uniqueLoginID,
                "-dir", destinationDir.path(percentEncoded: false),
            ]
            process.standardOutput = outputPipe
            process.standardError = outputPipe
            if let nullInput {
                process.standardInput = nullInput
            }

            let outputBuffer = LockedOutputBuffer()

            outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                let chunk = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                outputBuffer.append(chunk)

                let parsedProgress = Self.parseProgressPercentage(from: chunk)
                let parsedStatus = Self.parseStatusHint(from: chunk)
                if parsedProgress != nil || parsedStatus != nil {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let currentProgress: Double?
                        if let parsedProgress {
                            currentProgress = parsedProgress
                        } else if case .downloading(let prev, _) = self.downloadsByID[workshopID] {
                            currentProgress = prev
                        } else {
                            currentProgress = nil
                        }
                        let statusText: String
                        if let parsedStatus {
                            statusText = parsedStatus
                        } else if let pct = currentProgress {
                            statusText = String(format: "下载中 %.0f%%", pct * 100)
                        } else {
                            statusText = "下载中…"
                        }
                        self.downloadsByID[workshopID] = .downloading(progress: currentProgress, status: statusText)
                    }
                }
            }

            process.terminationHandler = { [weak self] finishedProcess in
                outputPipe.fileHandleForReading.readabilityHandler = nil
                let trailingData = outputPipe.fileHandleForReading.readDataToEndOfFile()
                if !trailingData.isEmpty {
                    let trailing = String(data: trailingData, encoding: .utf8) ?? ""
                    outputBuffer.append(trailing)
                }
                try? nullInput?.close()

                let finalOutput = outputBuffer.snapshot()
                let status = finishedProcess.terminationStatus
                Task { @MainActor [weak self] in
                    self?.activeProcesses.removeValue(forKey: workshopID)
                    let projectExists = FileManager.default.fileExists(
                        atPath: destinationDir.appendingPathComponent("project.json").path(percentEncoded: false)
                    )
                    if status == 0 && projectExists {
                        // Remove DepotDownloader's hidden staging metadata from the finished wallpaper directory.
                        let stagingDir = destinationDir.appendingPathComponent(".DepotDownloader", isDirectory: true)
                        try? FileManager.default.removeItem(at: stagingDir)
                        continuation.resume(returning: .success(()))
                        return
                    }

                    let lower = finalOutput.lowercased()
                    let needsAuth = lower.contains("enter account password")
                        || lower.contains("steam guard")
                        || lower.contains("two-factor")
                        || lower.contains("please enter")
                        || lower.contains("login failed")
                        || lower.contains("invalidpassword")
                        || lower.contains("accountlogondenied")
                        || lower.contains("expired")
                        || lower.contains("unable to login")

                    if needsAuth {
                        continuation.resume(returning: .failure(DownloadFailure(
                            message: "需要先在终端完成一次 Steam 登录授权",
                            needsAuth: true
                        )))
                    } else if lower.contains("not available") || lower.contains("access denied") || lower.contains("does not own") {
                        continuation.resume(returning: .failure(DownloadFailure(
                            message: "当前 Steam 账号未拥有 Wallpaper Engine 或无权限访问该条目",
                            needsAuth: false
                        )))
                    } else {
                        let summaryLine = finalOutput
                            .split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .last(where: { !$0.isEmpty }) ?? "下载失败 (退出码 \(status))"
                        continuation.resume(returning: .failure(DownloadFailure(
                            message: String(summaryLine.prefix(100)),
                            needsAuth: false
                        )))
                    }
                }
            }

            activeProcesses[workshopID] = process
            do {
                try process.run()
            } catch {
                activeProcesses.removeValue(forKey: workshopID)
                outputPipe.fileHandleForReading.readabilityHandler = nil
                try? nullInput?.close()
                continuation.resume(returning: .failure(DownloadFailure(
                    message: "无法启动下载引擎：\(error.localizedDescription)",
                    needsAuth: false
                )))
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func parseProgressPercentage(from text: String) -> Double? {
        let pattern = #"(\d{1,3}(?:\.\d+)?)%"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.matches(in: text, range: range).last,
              match.numberOfRanges > 1,
              let numRange = Range(match.range(at: 1), in: text),
              let value = Double(text[numRange]) else {
            return nil
        }
        return min(max(value / 100.0, 0), 1)
    }

    private nonisolated static func parseStatusHint(from text: String) -> String? {
        let lower = text.lowercased()
        if lower.contains("connecting to steam") || lower.contains("logging") {
            return "连接工坊…"
        }
        if lower.contains("downloading depot") || lower.contains("got depot key") || lower.contains("manifest") {
            return "获取资源…"
        }
        if lower.contains("total downloaded") {
            return "导入中…"
        }
        return nil
    }

    private static func locateDepotDownloader() -> URL? {
        var candidates: [String] = [
            managedDepotDownloaderURL.path(percentEncoded: false),
            "/opt/homebrew/bin/DepotDownloader",
            "/opt/homebrew/bin/depotdownloader",
            "/usr/local/bin/DepotDownloader",
            "/usr/local/bin/depotdownloader",
        ]
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for entry in pathEntries where !entry.isEmpty {
            candidates.append(entry + "/DepotDownloader")
            candidates.append(entry + "/depotdownloader")
        }

        var seen = Set<String>()
        for candidate in candidates {
            guard seen.insert(candidate).inserted else { continue }
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL
            }
        }
        return nil
    }

    private static func detectCachedSession() -> Bool {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        // Direct config paths (Linux / custom working directory)
        let directCandidates = [
            home.appendingPathComponent(".local/share/DepotDownloader/account.config"),
            home.appendingPathComponent(".local/share/DepotDownloader/DepotDownloader.config"),
            toolsDirectory.appendingPathComponent("account.config"),
            toolsDirectory.appendingPathComponent("DepotDownloader.config"),
        ]
        for url in directCandidates {
            if let attrs = try? fm.attributesOfItem(atPath: url.path(percentEncoded: false)),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 16 {
                return true
            }
        }

        // macOS .NET System.IO.IsolatedStorage path used by DepotDownloader 3.x:
        // ~/Library/Application Support/IsolatedStorage/<hash>/<hash>/Url.<hash>/AssemFiles/account.config
        let isolatedRoots = [
            home.appendingPathComponent("Library/Application Support/IsolatedStorage", isDirectory: true),
            home.appendingPathComponent(".local/share/IsolatedStorage", isDirectory: true),
        ]
        for root in isolatedRoots where fm.fileExists(atPath: root.path(percentEncoded: false)) {
            if let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let fileURL as URL in enumerator {
                    guard fileURL.lastPathComponent == "account.config" else { continue }
                    if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                       values.isRegularFile == true,
                       (values.fileSize ?? 0) > 16 {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func shellEscaped(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@%_+=:,./-"))
        if !value.isEmpty, value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
