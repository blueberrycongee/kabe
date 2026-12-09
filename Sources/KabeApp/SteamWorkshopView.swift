import AppKit
import KabeCore
import SwiftUI

public struct SteamWorkshopView: View {
    @Bindable var state: KabeAppState
    @Bindable var store: SteamWorkshopStore

    private let columns = [
        GridItem(.adaptive(minimum: 248, maximum: 310), spacing: 16, alignment: .top),
    ]

    private var installedByID: [String: WorkshopItem] {
        Dictionary(state.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public init(state: KabeAppState, store: SteamWorkshopStore) {
        self.state = state
        self.store = store
    }

    public var body: some View {
        KabeScrollView(topInset: 64, bottomInset: 16) {
            VStack(alignment: .leading, spacing: 16) {
                filterAndAccountBar
                    .zIndex(10)

                if let error = store.loadError, store.items.isEmpty {
                    errorState(error)
                } else if store.isLoading && store.items.isEmpty {
                    loadingState
                } else if store.items.isEmpty {
                    emptyState
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(store.items) { item in
                            let localItem = installedByID[item.id]
                            let isActive = localItem.map { !state.assignedDisplays(for: $0).isEmpty } ?? false
                            WorkshopCatalogCardView(
                                item: item,
                                installedItem: localItem,
                                isActive: isActive,
                                downloadPhase: store.downloadsByID[item.id],
                                onDownload: {
                                    store.downloadAndApply(item: item, appState: state)
                                },
                                onCancelDownload: {
                                    store.cancelDownload(for: item.id)
                                },
                                onApplyInstalled: { installed in
                                    state.selectItem(installed, openInspector: false)
                                    state.applyWallpaper(installed, toDisplay: nil)
                                },
                                onOpenAccountSetup: {
                                    store.pendingDownloadAfterAuth = item
                                    state.presentSteamAccountSheet()
                                }
                            )
                        }
                    }
                    .opacity(store.isLoading ? 0.6 : 1)

                    paginationBar
                }
            }
            .padding(.top, 68)
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            store.refreshEngineAndSessionState()
            store.ensureInitialLoad()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refreshEngineAndSessionState()
        }
    }

    private var filterAndAccountBar: some View {
        KabeGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(SteamWorkshopTypeFilter.allCases) { filter in
                    let isSelected = store.typeFilter == filter
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            store.selectTypeFilter(filter)
                        }
                    } label: {
                        Text(filter.displayTitle)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background {
                                if isSelected {
                                    Capsule().fill(Color.accentColor.opacity(0.18))
                                }
                            }
                            .kabeGlass(in: Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if !store.submittedSearchText.isEmpty {
                    HStack(spacing: 5) {
                        Text("「\(store.submittedSearchText)」")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Button {
                            store.clearSearch()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .kabeGlass(in: Capsule(), interactive: true)
                }

                Spacer(minLength: 8)

                if store.totalCount > 0 {
                    Text(Self.formattedTotalCount(store.totalCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if store.submittedSearchText.isEmpty {
                    Menu {
                        ForEach(SteamWorkshopSort.allCases) { sortOption in
                            Button {
                                store.selectSort(sortOption)
                            } label: {
                                if store.sort == sortOption {
                                    Label(sortOption.displayTitle, systemImage: "checkmark")
                                } else {
                                    Text(sortOption.displayTitle)
                                }
                            }
                        }
                    } label: {
                        Label(store.sort.displayTitle, systemImage: "arrow.up.arrow.down")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .kabeGlass(in: Capsule(), interactive: true)
                    .help("排序方式")
                }

                steamAccountStatusButton
            }
        }
    }

    private var steamAccountStatusButton: some View {
        Button {
            state.presentSteamAccountSheet()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(accountStatusDotColor)
                    .frame(width: 7, height: 7)
                Text(accountStatusLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .kabeGlass(in: Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("配置 Steam 账号与原生下载引擎")
    }

    private var accountStatusDotColor: Color {
        if store.isReadyForOneClickDownload {
            return .green
        }
        if store.depotDownloaderURL != nil {
            return .orange
        }
        return .secondary
    }

    private var accountStatusLabel: String {
        if store.depotDownloaderURL == nil {
            return "安装引擎"
        }
        if store.trimmedUsername.isEmpty {
            return "登录 Steam"
        }
        if store.hasCachedSteamSession {
            return store.trimmedUsername
        }
        return "\(store.trimmedUsername) · 待授权"
    }

    private var paginationBar: some View {
        HStack(spacing: 12) {
            Spacer()

            Button {
                store.loadPage(store.currentPage - 1)
            } label: {
                Label("上一页", systemImage: "chevron.left")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.plain)
            .kabeGlass(in: Capsule(), interactive: true)
            .disabled(store.currentPage <= 1 || store.isLoading)
            .opacity(store.currentPage <= 1 ? 0.45 : 1)

            Text("第 \(store.currentPage) / \(min(store.totalPages, 1000)) 页")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)

            Button {
                store.loadPage(store.currentPage + 1)
            } label: {
                HStack(spacing: 4) {
                    Text("下一页")
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            .buttonStyle(.plain)
            .kabeGlass(in: Capsule(), interactive: true)
            .disabled(store.currentPage >= store.totalPages || store.isLoading)
            .opacity(store.currentPage >= store.totalPages ? 0.45 : 1)

            Spacer()
        }
        .padding(.top, 8)
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text("正在连接 Steam 创意工坊…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 120)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.orange)
            Text("无法加载 Steam 创意工坊")
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("重试") {
                store.loadPage(store.currentPage)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 100)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text("未找到匹配的创意工坊壁纸")
                .font(.headline)
                .foregroundStyle(.secondary)
            if !store.submittedSearchText.isEmpty || store.typeFilter != .all {
                Button("重置筛选") {
                    store.typeFilter = .all
                    store.clearSearch()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 100)
    }

    private static func formattedTotalCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.2fM 项", Double(count) / 1_000_000.0)
        }
        if count >= 10_000 {
            return String(format: "%.1f万 项", Double(count) / 10_000.0)
        }
        return "\(count) 项"
    }
}

// MARK: - Workshop Card

private struct WorkshopCatalogCardView: View {
    let item: SteamWorkshopCatalogItem
    let installedItem: WorkshopItem?
    let isActive: Bool
    let downloadPhase: WorkshopDownloadPhase?
    let onDownload: () -> Void
    let onCancelDownload: () -> Void
    let onApplyInstalled: (WorkshopItem) -> Void
    let onOpenAccountSetup: () -> Void

    @State private var isHovered = false
    private let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    private var isDownloadingOrFailed: Bool {
        switch downloadPhase {
        case .downloading, .failed: return true
        default: return false
        }
    }

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .overlay {
                RemotePreviewThumbnailView(url: item.previewURL, type: item.wallpaperType)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                if isHovered {
                    Text(item.wallpaperType.displayName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(.black.opacity(0.42), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                        .padding(10)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .overlay(alignment: .topTrailing) {
                topRightOverlay
                    .padding(10)
            }
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.18), .black.opacity(0.76)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 76)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        metadataSubtitle
                        Spacer(minLength: 4)
                        if isActive {
                            Circle()
                                .fill(.green)
                                .frame(width: 7, height: 7)
                                .shadow(color: .green.opacity(0.75), radius: 4)
                        } else if installedItem != nil && !isHovered && !isDownloadingOrFailed {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.78))
                        }
                    }
                }
                .padding(.horizontal, 11)
                .padding(.bottom, 9)
            }
            .clipShape(cardShape)
            .contentShape(cardShape)
            .overlay(
                cardShape.strokeBorder(
                    isActive ? Color.accentColor.opacity(0.92) : Color.white.opacity(isHovered ? 0.28 : 0.10),
                    lineWidth: isActive ? 2 : 0.75
                )
                .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(isHovered ? 0.20 : 0.08), radius: isHovered ? 12 : 4, y: isHovered ? 6 : 2)
            .scaleEffect(isHovered ? 1.012 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
            .onTapGesture(count: 2) {
                if let installedItem {
                    onApplyInstalled(installedItem)
                } else if !isDownloadingOrFailed {
                    onDownload()
                }
            }
            .contextMenu {
                if let installedItem {
                    Button {
                        onApplyInstalled(installedItem)
                    } label: {
                        Label("设为壁纸", systemImage: "display")
                    }
                } else {
                    Button {
                        onDownload()
                    } label: {
                        Label("下载并应用", systemImage: "arrow.down.circle")
                    }
                }

                Divider()

                Button {
                    NSWorkspace.shared.open(item.workshopWebURL)
                } label: {
                    Label("在浏览器中打开 Steam 页面", systemImage: "safari")
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.id, forType: .string)
                } label: {
                    Label("复制创意工坊 ID (\(item.id))", systemImage: "doc.on.doc")
                }
            }
    }

    @ViewBuilder
    private var topRightOverlay: some View {
        if isDownloadingOrFailed || isHovered {
            actionControl
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
        }
    }

    private var metadataSubtitle: some View {
        HStack(spacing: 5) {
            if let creator = item.creatorName, !creator.isEmpty {
                Text(creator)
                    .lineLimit(1)
            }
            if item.fileSizeBytes > 0 {
                if let creator = item.creatorName, !creator.isEmpty {
                    Text("·")
                        .opacity(0.55)
                }
                Text(Self.formattedSize(item.fileSizeBytes))
                    .monospacedDigit()
            }
        }
        .font(.caption2)
        .foregroundStyle(.white.opacity(0.72))
    }

    @ViewBuilder
    private var actionControl: some View {
        if case .downloading(let progress, let status) = downloadPhase {
            HStack(spacing: 6) {
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 44)
                        .tint(.white)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .colorScheme(.dark)
                }
                Text(status)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Button(action: onCancelDownload) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.82))
                }
                .buttonStyle(.plain)
                .help("取消下载")
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.black.opacity(0.68), in: Capsule())
        } else if case .failed(let message, let needsAuth) = downloadPhase {
            Button {
                if needsAuth {
                    onOpenAccountSetup()
                } else {
                    onDownload()
                }
            } label: {
                Label(needsAuth ? "授权 Steam" : "重试", systemImage: needsAuth ? "person.crop.circle.badge.exclamationmark" : "arrow.clockwise")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.88), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(message)
        } else if let installedItem {
            Button {
                onApplyInstalled(installedItem)
            } label: {
                Label(isActive ? "使用中" : "应用", systemImage: isActive ? "checkmark" : "play.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .kabeGlass(in: Capsule(), interactive: true)
        } else {
            Button(action: onDownload) {
                Label("下载", systemImage: "arrow.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .kabeGlass(in: Capsule(), interactive: true)
        }
    }

    private static func formattedSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private static func formattedSubscriptions(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM 订阅", Double(count) / 1_000_000.0)
        }
        if count >= 10_000 {
            return String(format: "%.1f万 订阅", Double(count) / 10_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk 订阅", Double(count) / 1_000.0)
        }
        return "\(count) 订阅"
    }
}

// MARK: - Remote Thumbnail View

private struct RemotePreviewThumbnailView: View {
    let url: URL?
    let type: WallpaperType

    @State private var image: NSImage?

    var body: some View {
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
                        .foregroundStyle(type.accentColor.opacity(0.5))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            guard let url else { return }
            if let cgImage = await RemoteThumbnailCache.shared.image(for: url) {
                image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
    }
}

// MARK: - Steam Account Setup Sheet

struct SteamAccountSetupSheet: View {
    @Bindable var state: KabeAppState
    @Bindable var store: SteamWorkshopStore
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copiedCommand = false

    private func closeModal() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Steam 创意工坊一键下载设置")
                        .font(.headline)
                    if let pending = store.pendingDownloadAfterAuth {
                        Text("完成授权后即可自动下载「\(pending.title)」")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text("使用原生 Apple Silicon DepotDownloader 与你已购买 Wallpaper Engine 的 Steam 账号")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                Button {
                    closeModal()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 24, height: 24)
                        .kabeGlass(in: Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("关闭")
            }

            Divider()

            // Step 1: Engine status
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("1. 原生下载引擎 (DepotDownloader)", systemImage: "cpu")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if store.depotDownloaderURL != nil {
                        Label("已就绪", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    } else {
                        Button {
                            Task {
                                await store.installNativeDownloaderEngine()
                            }
                        } label: {
                            if store.isInstallingEngine {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("一键安装")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isInstallingEngine)
                    }
                }
                if let err = store.engineInstallError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            // Step 2: Steam Username
            VStack(alignment: .leading, spacing: 8) {
                Label("2. Steam 登录账号名", systemImage: "person.crop.circle")
                    .font(.subheadline.weight(.semibold))

                TextField("输入你的 Steam 登录账号名（非个人昵称）", text: $store.steamUsername)
                    .textFieldStyle(.roundedBorder)

                Text("Kabe 仅保存账号名，绝不读取或保存你的 Steam 密码。登录令牌由官方 DepotDownloader 本地安全缓存。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Step 3: One-time Steam Guard authentication
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("3. 完成一次 Steam Guard 授权", systemImage: "lock.shield")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if store.hasCachedSteamSession {
                        Label("已检测到登录缓存", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    } else {
                        Text("尚未授权")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        store.openTerminalForSteamLogin(useQRCode: false)
                    } label: {
                        Label("终端密码 + 令牌登录", systemImage: "terminal")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.depotDownloaderURL == nil || store.trimmedUsername.isEmpty)

                    Button {
                        store.openTerminalForSteamLogin(useQRCode: true)
                    } label: {
                        Label("终端手机扫码登录", systemImage: "qrcode")
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.depotDownloaderURL == nil)

                    Button {
                        let cmd = store.terminalLoginCommand(useQRCode: store.trimmedUsername.isEmpty)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        copiedCommand = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.6))
                            copiedCommand = false
                        }
                    } label: {
                        Label(copiedCommand ? "已复制" : "复制命令", systemImage: copiedCommand ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.depotDownloaderURL == nil)
                }

                if let launchMsg = store.lastLoginLaunchMessage {
                    Text(launchMsg)
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text("首次授权后会由官方下载引擎本地持久化刷新令牌，之后每次下载自动复用，无需重新登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack {
                Button("刷新状态") {
                    store.refreshEngineAndSessionState()
                }
                .buttonStyle(.bordered)

                Spacer()

                if let pending = store.pendingDownloadAfterAuth, store.isReadyForOneClickDownload {
                    Button("继续下载「\(pending.title)」") {
                        store.pendingDownloadAfterAuth = nil
                        closeModal()
                        store.downloadAndApply(item: pending, appState: state)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button("完成") {
                    store.refreshEngineAndSessionState()
                    closeModal()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear {
            store.lastLoginLaunchMessage = nil
            store.refreshEngineAndSessionState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refreshEngineAndSessionState()
        }
    }
}
