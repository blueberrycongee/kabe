import AppKit
import KabeCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Liquid Glass Helpers

public extension View {
    @ViewBuilder
    func kabeGlass<S: InsettableShape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
        }
    }

    /// Refines macOS `NSScrollView` chrome so scrollbars always use modern auto-fading overlay style,
    /// stay inset below floating toolbars, and never show legacy solid-gray tracks on mouse devices.
    func kabeRefinedScrollChrome(
        topInset: CGFloat = 64,
        bottomInset: CGFloat = 14,
        hideIndicators: Bool = false
    ) -> some View {
        self
            .scrollIndicators(hideIndicators ? .hidden : .automatic)
            .contentMargins(.top, topInset, for: .scrollIndicators)
            .contentMargins(.bottom, bottomInset, for: .scrollIndicators)
            .contentMargins(.trailing, 3, for: .scrollIndicators)
    }
}

public struct KabeScrollView<Content: View>: View {
    private let topInset: CGFloat
    private let bottomInset: CGFloat
    private let hideIndicators: Bool
    private let content: Content

    public init(
        topInset: CGFloat = 64,
        bottomInset: CGFloat = 14,
        hideIndicators: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.hideIndicators = hideIndicators
        self.content = content()
    }

    public var body: some View {
        ScrollView {
            content
                .background(
                    KabeScrollViewRefiner(
                        topInset: topInset,
                        bottomInset: bottomInset,
                        hideIndicators: hideIndicators
                    )
                    .frame(width: 0, height: 0)
                )
        }
        .kabeRefinedScrollChrome(topInset: topInset, bottomInset: bottomInset, hideIndicators: hideIndicators)
    }
}

private struct KabeScrollViewRefiner: NSViewRepresentable {
    let topInset: CGFloat
    let bottomInset: CGFloat
    let hideIndicators: Bool

    func makeNSView(context: Context) -> ScrollRefinerAnchorView {
        let view = ScrollRefinerAnchorView()
        view.configure(topInset: topInset, bottomInset: bottomInset, hideIndicators: hideIndicators)
        return view
    }

    func updateNSView(_ nsView: ScrollRefinerAnchorView, context: Context) {
        nsView.configure(topInset: topInset, bottomInset: bottomInset, hideIndicators: hideIndicators)
    }
}

private final class ScrollRefinerAnchorView: NSView {
    private var topInset: CGFloat = 64
    private var bottomInset: CGFloat = 14
    private var hideIndicators = false
    nonisolated(unsafe) private var styleObserver: (any NSObjectProtocol)?

    deinit {
        if let styleObserver {
            NotificationCenter.default.removeObserver(styleObserver)
        }
    }

    func configure(topInset: CGFloat, bottomInset: CGFloat, hideIndicators: Bool) {
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.hideIndicators = hideIndicators
        if styleObserver == nil {
            styleObserver = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyToEnclosingScrollView()
                }
            }
        }
        applyToEnclosingScrollView()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyToEnclosingScrollView()
        DispatchQueue.main.async { [weak self] in
            self?.applyToEnclosingScrollView()
        }
    }

    override func layout() {
        super.layout()
        applyToEnclosingScrollView()
    }

    private func applyToEnclosingScrollView() {
        guard let scrollView = enclosingScrollView else { return }
        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
        }
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        if hideIndicators {
            scrollView.hasVerticalScroller = false
            scrollView.verticalScroller?.isHidden = true
        } else {
            scrollView.hasVerticalScroller = true
            scrollView.verticalScroller?.isHidden = false
            scrollView.verticalScroller?.controlSize = .small
            let targetInsets = NSEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 3)
            if scrollView.scrollerInsets.top != targetInsets.top
                || scrollView.scrollerInsets.bottom != targetInsets.bottom
                || scrollView.scrollerInsets.right != targetInsets.right {
                scrollView.scrollerInsets = targetInsets
            }
        }
    }
}

public struct KabeGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

public struct KabeAmbientBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)

            RadialGradient(
                colors: [
                    Color.accentColor.opacity(colorScheme == .dark ? 0.08 : 0.045),
                    Color.clear,
                ],
                center: .topLeading,
                startRadius: 60,
                endRadius: 620
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - Model Display Extensions

extension WallpaperType {
    public var displayName: String {
        switch self {
        case .scene: return "场景"
        case .video: return "视频"
        case .web: return "网页"
        case .application: return "应用"
        case .unknown: return "其他"
        }
    }

    public var symbolName: String {
        switch self {
        case .scene: return "cube.transparent"
        case .video: return "film"
        case .web: return "globe"
        case .application: return "app.dashed"
        case .unknown: return "doc"
        }
    }

    public var accentColor: Color {
        switch self {
        case .scene: return .indigo
        case .video: return .teal
        case .web: return .blue
        case .application: return .orange
        case .unknown: return .secondary
        }
    }
}

extension PlaybackState {
    public var label: String {
        switch self {
        case .playing: return "运行中"
        case .pausedByUser: return "已暂停"
        case .pausedByFullscreen: return "全屏暂停"
        case .pausedByOcclusion: return "遮挡暂停"
        case .pausedByFocusedApp: return "前台暂停"
        case .pausedByBattery: return "省电暂停"
        case .pausedByLockScreen: return "锁屏暂停"
        case .stopped: return "空闲"
        }
    }

    public var tintColor: Color {
        switch self {
        case .playing: return .green
        case .pausedByUser, .pausedByFullscreen, .pausedByOcclusion, .pausedByFocusedApp, .pausedByBattery, .pausedByLockScreen:
            return .orange
        case .stopped: return .secondary
        }
    }
}

// MARK: - Shared UI Components

public struct PlaybackStatusPill: View {
    public let state: PlaybackState

    public init(state: PlaybackState) {
        self.state = state
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(state.tintColor)
                .frame(width: 6, height: 6)
            Text(state.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.55), in: Capsule())
    }
}

public struct PreviewThumbnailView: View {
    public let url: URL?
    public let type: WallpaperType
    public var maxPixelSize: Int = 560

    @State private var image: NSImage?
    @State private var didAttemptLoad = false

    public init(url: URL?, type: WallpaperType, maxPixelSize: Int = 560) {
        self.url = url
        self.type = type
        self.maxPixelSize = maxPixelSize
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                } else {
                    LinearGradient(
                        colors: [
                            type.accentColor.opacity(0.24),
                            type.accentColor.opacity(0.08),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: type.symbolName)
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(type.accentColor.opacity(didAttemptLoad ? 0.78 : 0.45))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            didAttemptLoad = false
            guard let url else {
                didAttemptLoad = true
                return
            }
            let cgImage = await PreviewImageCache.shared.thumbnail(for: url, maxPixelSize: maxPixelSize)
            if let cgImage {
                image = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
            didAttemptLoad = true
        }
    }
}

private enum SteamCMDLoginMode: String, CaseIterable, Identifiable {
    case anonymous
    case steamAccount

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anonymous: return "匿名下载"
        case .steamAccount: return "Steam 账号"
        }
    }
}

@MainActor
@Observable
private final class SteamCMDAssistantModel: @unchecked Sendable {
    var loginMode: SteamCMDLoginMode = .anonymous
    var steamUsername = ""
    var detectedSteamCMDURL: URL?
    var isRunning = false
    var processOutput = ""
    var lastExitCode: Int32?
    var downloadedItemDirectory: URL?
    var copiedWorkshopCommand = false
    var copiedAssetsCommand = false
    var copiedInstallCommand = false

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var outputPipe: Pipe?
    @ObservationIgnored private var processContinuation: CheckedContinuation<Int32, Never>?

    init() {
        refreshSteamCMDDetection()
    }

    var trimmedSteamUsername: String {
        steamUsername.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var steamCMDWorkingDirectory: URL {
        Self.steamCMDWorkingDirectory
    }

    var workshopDownloadRoot: URL {
        Self.steamCMDWorkingDirectory
            .appendingPathComponent("steamapps", isDirectory: true)
            .appendingPathComponent("workshop", isDirectory: true)
            .appendingPathComponent("content", isDirectory: true)
            .appendingPathComponent("431960", isDirectory: true)
    }

    static var steamCMDWorkingDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Kabe", isDirectory: true)
            .appendingPathComponent("SteamCMD", isDirectory: true)
    }

    func refreshSteamCMDDetection() {
        detectedSteamCMDURL = Self.locateSteamCMD()
    }

    func workshopCommand(for input: String) -> String {
        let workshopID = KabeAppState.extractWorkshopID(from: input) ?? "<WORKSHOP_ID>"
        let login: String
        switch loginMode {
        case .anonymous:
            login = "anonymous"
        case .steamAccount:
            login = trimmedSteamUsername.isEmpty ? "<Steam账号>" : Self.shellEscaped(trimmedSteamUsername)
        }
        return "\(controlledWorkingDirectoryPrefix())\(shellExecutablePrefix()) +login \(login) +workshop_download_item 431960 \(workshopID) +quit"
    }

    var officialAssetsCommand: String {
        let login = trimmedSteamUsername.isEmpty ? "<Steam账号>" : Self.shellEscaped(trimmedSteamUsername)
        return "\(controlledWorkingDirectoryPrefix())\(shellExecutablePrefix()) +login \(login) +@sSteamCmdForcePlatformType windows +app_update 431960 +quit"
    }

    func copyWorkshopCommand(for input: String) {
        copyToPasteboard(workshopCommand(for: input))
        copiedWorkshopCommand = true
        resetCopyFlagLater(\.copiedWorkshopCommand)
    }

    func copyOfficialAssetsCommand() {
        copyToPasteboard(officialAssetsCommand)
        copiedAssetsCommand = true
        resetCopyFlagLater(\.copiedAssetsCommand)
    }

    func copyInstallCommand() {
        copyToPasteboard("brew install --cask steamcmd")
        copiedInstallCommand = true
        resetCopyFlagLater(\.copiedInstallCommand)
    }

    func runAnonymousWorkshopDownload(input: String) {
        guard !isRunning,
              loginMode == .anonymous,
              let executableURL = detectedSteamCMDURL,
              let workshopID = KabeAppState.extractWorkshopID(from: input) else {
            return
        }

        isRunning = true
        processOutput = ""
        lastExitCode = nil
        downloadedItemDirectory = nil
        let arguments = ["+login", "anonymous", "+workshop_download_item", "431960", workshopID, "+quit"]
        Task { [weak self] in
            guard let self else { return }
            let exitCode = await self.executeSteamCMD(executableURL: executableURL, arguments: arguments)
            self.isRunning = false
            self.lastExitCode = exitCode
        }
    }

    func cancelRun() {
        process?.terminate()
    }

    private func executeSteamCMD(executableURL: URL, arguments: [String]) async -> Int32 {
        do {
            try FileManager.default.createDirectory(at: Self.steamCMDWorkingDirectory, withIntermediateDirectories: true)
        } catch {
            appendProcessOutput("无法创建 SteamCMD 工作目录：\(error.localizedDescription)\n")
            return -1
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = executableURL
            process.arguments = arguments
            process.currentDirectoryURL = Self.steamCMDWorkingDirectory
            process.standardOutput = pipe
            process.standardError = pipe

            self.process = process
            self.outputPipe = pipe
            self.processContinuation = continuation

            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                Task { @MainActor [weak self] in
                    self?.appendProcessOutput(text)
                }
            }

            process.terminationHandler = { [weak self] process in
                let status = process.terminationStatus
                Task { @MainActor [weak self] in
                    self?.processDidTerminate(status: status)
                }
            }

            appendProcessOutput("$ \(shellExecutablePrefix()) \(arguments.joined(separator: " "))\n")
            do {
                try process.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                process.terminationHandler = nil
                self.process = nil
                self.outputPipe = nil
                self.processContinuation = nil
                appendProcessOutput("无法启动 steamcmd：\(error.localizedDescription)\n")
                continuation.resume(returning: -1)
            }
        }
    }

    private func processDidTerminate(status: Int32) {
        if let outputPipe {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            let remaining = outputPipe.fileHandleForReading.readDataToEndOfFile()
            if !remaining.isEmpty {
                appendProcessOutput(String(data: remaining, encoding: .utf8) ?? String(decoding: remaining, as: UTF8.self))
            }
        }
        appendProcessOutput("\n[steamcmd 已退出，状态码 \(status)]\n")
        process = nil
        outputPipe = nil
        let continuation = processContinuation
        processContinuation = nil
        continuation?.resume(returning: status)
    }

    private func appendProcessOutput(_ text: String) {
        processOutput += text
        if processOutput.count > 24_000 {
            processOutput = String(processOutput.suffix(18_000))
        }
        updateDownloadedItemDirectoryFromOutput()
    }

    private func updateDownloadedItemDirectoryFromOutput() {
        let pattern = #"(?i)downloaded item \d+ to \"([^\"]+)\""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let range = NSRange(processOutput.startIndex..<processOutput.endIndex, in: processOutput)
        guard let match = regex.matches(in: processOutput, range: range).last,
              match.numberOfRanges > 1,
              let pathRange = Range(match.range(at: 1), in: processOutput) else {
            return
        }
        downloadedItemDirectory = URL(fileURLWithPath: String(processOutput[pathRange])).standardizedFileURL
    }

    private func resetCopyFlagLater(_ keyPath: ReferenceWritableKeyPath<SteamCMDAssistantModel, Bool>) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard let self else { return }
            self[keyPath: keyPath] = false
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func shellExecutablePrefix() -> String {
        Self.shellEscaped(detectedSteamCMDURL?.path(percentEncoded: false) ?? "steamcmd")
    }

    private func controlledWorkingDirectoryPrefix() -> String {
        let path = Self.shellEscaped(Self.steamCMDWorkingDirectory.path(percentEncoded: false))
        return "mkdir -p \(path) && cd \(path) && "
    }

    private static func shellEscaped(_ value: String) -> String {
        let safeCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@%_+=:,./-"))
        if !value.isEmpty, value.unicodeScalars.allSatisfy({ safeCharacters.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func locateSteamCMD() -> URL? {
        var candidates = ["/opt/homebrew/bin/steamcmd", "/usr/local/bin/steamcmd"]
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        candidates.append(contentsOf: pathEntries.map { $0 + "/steamcmd" })

        var seen = Set<String>()
        for candidate in candidates {
            guard !candidate.isEmpty, seen.insert(candidate).inserted else { continue }
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL
            }
        }
        return nil
    }
}

public struct SteamCMDAssistantSheet: View {
    private enum AssistantMode: String, CaseIterable, Identifiable {
        case workshop
        case assets

        var id: String { rawValue }

        var title: String {
            switch self {
            case .workshop: return "下载工坊壁纸"
            case .assets: return "Steam 官方共享资源"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Bindable var state: KabeAppState
    private let onClose: (() -> Void)?
    @State private var mode: AssistantMode = .workshop
    @State private var model = SteamCMDAssistantModel()

    private func closeModal() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private var extractedID: String? {
        KabeAppState.extractWorkshopID(from: state.steamCMDInput)
    }

    private var canRunDirectDownload: Bool {
        model.loginMode == .anonymous && extractedID != nil && model.detectedSteamCMDURL != nil && !model.isRunning
    }

    private var preferredImportURL: URL {
        model.downloadedItemDirectory ?? model.workshopDownloadRoot
    }

    private var downloadRootExists: Bool {
        FileManager.default.fileExists(atPath: preferredImportURL.path(percentEncoded: false))
    }

    public init(state: KabeAppState, onClose: (() -> Void)? = nil) {
        self.state = state
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.45)

            Picker("助手模式", selection: $mode) {
                ForEach(AssistantMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Group {
                switch mode {
                case .workshop:
                    workshopDownloadPane
                case .assets:
                    officialAssetsPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.45)
            footer
        }
        .frame(width: 640, height: 620)
        .background(KabeAmbientBackground())
        .onAppear {
            model.refreshSteamCMDDetection()
        }
        .onDisappear {
            model.cancelRun()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Steam 创意工坊 & 共享资源助手")
                    .font(.headline)
                Text("下载工坊壁纸，或获取 Wallpaper Engine 官方 assets/ 资源")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                closeModal()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .kabeGlass(in: Circle(), interactive: true)
            .help("关闭")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.isRunning {
                ProgressView()
                    .controlSize(.small)
                Text("SteamCMD 正在下载，可随时取消")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let exitCode = model.lastExitCode {
                Image(systemName: exitCode == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(exitCode == 0 ? .green : .orange)
                Text(exitCode == 0 ? "下载完成，可导入并扫描下载目录" : "SteamCMD 已退出（状态码 \(exitCode)）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.detectedSteamCMDURL == nil ? "未检测到 steamcmd，可复制安装命令后重试" : "已检测到 steamcmd")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("完成") {
                closeModal()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }

    private var workshopDownloadPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sectionCard {
                    assistantCardHeader(
                        icon: "photo.on.rectangle.angled",
                        title: "下载 Wallpaper Engine 工坊壁纸",
                        subtitle: "粘贴创意工坊链接或物品 ID。许多物品要求使用拥有 Wallpaper Engine 的 Steam 账号登录。"
                    )

                    TextField("https://steamcommunity.com/sharedfiles/filedetails/?id=… 或工坊 ID", text: $state.steamCMDInput)
                        .textFieldStyle(.roundedBorder)

                    HStack {
                        if let extractedID {
                            Label("已识别 ID \(extractedID)", systemImage: "checkmark.circle.fill")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.green)
                        } else {
                            Label("请输入有效的工坊链接或数字 ID", systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }

                sectionCard {
                    HStack {
                        Text("登录方式")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Picker("登录方式", selection: $model.loginMode) {
                            ForEach(SteamCMDLoginMode.allCases) { loginMode in
                                Text(loginMode.title).tag(loginMode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }

                    if model.loginMode == .steamAccount {
                        TextField("Steam 用户名", text: $model.steamUsername)
                            .textFieldStyle(.roundedBorder)
                        Label("账号登录通常需要密码或 Steam Guard 交互验证；请复制命令到终端完成登录。", systemImage: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text("匿名模式可直接一键下载允许匿名获取的工坊物品。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                sectionCard {
                    steamCMDStatusRow
                }

                commandBlock(
                    command: model.workshopCommand(for: state.steamCMDInput),
                    copied: model.copiedWorkshopCommand,
                    copyTitle: "复制终端命令"
                ) {
                    model.copyWorkshopCommand(for: state.steamCMDInput)
                }

                HStack(spacing: 10) {
                    Button {
                        model.runAnonymousWorkshopDownload(input: state.steamCMDInput)
                    } label: {
                        Label(model.isRunning ? "下载中…" : "一键下载", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRunDirectDownload)

                    if model.isRunning {
                        Button("取消") {
                            model.cancelRun()
                        }
                        .buttonStyle(.bordered)
                    }

                    Button {
                        Task {
                            await state.importFolder(url: preferredImportURL)
                        }
                    } label: {
                        Label("导入并扫描下载目录", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!downloadRootExists)

                    if downloadRootExists {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([preferredImportURL])
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.bordered)
                        .help("打开下载目录")
                    }

                    Spacer()
                }

                if model.loginMode == .steamAccount {
                    Text("账号登录模式下请复制上方命令到终端运行；完成下载后回到这里点击“导入并扫描下载目录”。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if model.detectedSteamCMDURL == nil {
                    HStack(spacing: 8) {
                        Text("未检测到 steamcmd。安装后 Kabe 会自动识别常见 Homebrew 路径与 PATH。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button(model.copiedInstallCommand ? "已复制" : "复制安装命令") {
                            model.copyInstallCommand()
                        }
                        .controlSize(.small)
                    }
                }

                outputConsole
            }
            .padding(18)
        }
    }

    private var officialAssetsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sectionCard {
                    assistantCardHeader(
                        icon: "shippingbox.fill",
                        title: "Steam 官方共享资源（assets/）",
                        subtitle: "Kabe 开箱内置 \(state.builtinEffectCount)+ 纯净特效实现；拥有 Steam 版 Wallpaper Engine 的用户也可以叠加官方 assets/，获得 100% Shader 对齐。"
                    )

                    HStack(spacing: 8) {
                        Label(
                            state.resolvedEffectiveAssetsPath == nil
                                ? "已就绪 · 内置 \(state.builtinEffectCount)+ 特效引擎，可选配 Steam 官方资源"
                                : "已启用 Steam 官方共享资源",
                            systemImage: "checkmark.seal.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.green.opacity(0.11), in: Capsule())

                        Spacer()
                    }
                }

                sectionCard {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("当前资源目录")
                                .font(.subheadline.weight(.medium))
                            Text(state.resolvedEffectiveAssetsPath?.path(percentEncoded: false) ?? "自动使用 Kabe 内置资源，未强制绑定官方 assets/")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button("选择 assets 目录…") {
                            if let folder = openFolderPanel(title: "选择 wallpaper_engine/assets 目录") {
                                state.setAssetsPath(folder)
                            }
                        }
                        .controlSize(.small)
                    }
                }

                sectionCard {
                    assistantCardHeader(
                        icon: "terminal.fill",
                        title: "一键获取官方 assets/",
                        subtitle: "需要拥有 Wallpaper Engine（AppID 431960）的 Steam 账号。首次登录可能要求密码与 Steam Guard，因此建议在终端中执行。"
                    )

                    TextField("Steam 用户名", text: $model.steamUsername)
                        .textFieldStyle(.roundedBorder)
                }

                commandBlock(
                    command: model.officialAssetsCommand,
                    copied: model.copiedAssetsCommand,
                    copyTitle: "复制一键命令"
                ) {
                    model.copyOfficialAssetsCommand()
                }

                Text("执行完成后选择 steamcmd 工作目录下的 steamapps/common/wallpaper_engine/assets，Kabe 会优先使用官方资源并保留内置资源作为兜底。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(18)
        }
    }

    private var steamCMDStatusRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: model.detectedSteamCMDURL == nil ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(model.detectedSteamCMDURL == nil ? .orange : .green)
                .font(.title3)

            VStack(alignment: .leading, spacing: 3) {
                Text("本地 steamcmd")
                    .font(.subheadline.weight(.medium))
                Text(model.detectedSteamCMDURL?.path(percentEncoded: false) ?? "未在 /opt/homebrew/bin、/usr/local/bin 或 PATH 中找到")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            Spacer()

            Button {
                model.refreshSteamCMDDetection()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help("重新检测")
        }
    }

    private func assistantCardHeader(icon: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sectionCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary.opacity(0.72), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.quaternary.opacity(0.7), lineWidth: 0.75)
        )
    }

    private func commandBlock(command: String, copied: Bool, copyTitle: String, copyAction: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("终端命令")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copyAction()
                } label: {
                    Label(copied ? "已复制" : copyTitle, systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
            }

            Text(command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    @ViewBuilder
    private var outputConsole: some View {
        if model.isRunning || !model.processOutput.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isRunning ? .green : .secondary)
                        .frame(width: 6, height: 6)
                    Text("实时输出")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        Text(model.processOutput.isEmpty ? "正在启动 steamcmd…" : model.processOutput)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.green.opacity(0.92))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .id("outputBottom")
                    }
                    .frame(height: 132)
                    .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onChange(of: model.processOutput) { _, _ in
                        proxy.scrollTo("outputBottom", anchor: .bottom)
                    }
                }
            }
        }
    }
}

// MARK: - Utilities

public func formatBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useKB, .useMB, .useGB]
    return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
}

@MainActor
public func openFolderPanel(
    title: String,
    canChooseFiles: Bool = false,
    canChooseDirectories: Bool = true,
    allowedExtensions: [String] = []
) -> URL? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.canChooseFiles = canChooseFiles
    panel.canChooseDirectories = canChooseDirectories
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    if !allowedExtensions.isEmpty {
        panel.allowedContentTypes = allowedExtensions.compactMap { ext in
            .init(filenameExtension: ext.trimmingCharacters(in: CharacterSet(charactersIn: ". ")))
        }
    }
    return panel.runModal() == .OK ? panel.url : nil
}
