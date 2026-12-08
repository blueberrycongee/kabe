import AppKit
import Foundation
import ImageIO
import KabeCore
import KabeShader
import Observation
import ServiceManagement

public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case library
    case workshop
    case displays
    case performance

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .library: return "壁纸"
        case .workshop: return "创意工坊"
        case .displays: return "显示器"
        case .performance: return "设置"
        }
    }

    public var systemImage: String {
        switch self {
        case .library: return "photo.on.rectangle.angled"
        case .workshop: return "sparkles.rectangle.stack"
        case .displays: return "display.2"
        case .performance: return "slider.horizontal.3"
        }
    }
}

public enum WallpaperTypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case favorites
    case scene
    case video
    case web

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .favorites: return "收藏"
        case .scene: return "场景"
        case .video: return "视频"
        case .web: return "网页"
        }
    }

    public func matches(_ type: WallpaperType, isFavorite: Bool = false) -> Bool {
        switch self {
        case .all: return true
        case .favorites: return isFavorite
        case .scene: return type == .scene
        case .video: return type == .video
        case .web: return type == .web
        }
    }
}

public enum LibrarySortOrder: String, CaseIterable, Identifiable, Sendable {
    case title
    case workshopID
    case sizeDescending

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .title: return "名称"
        case .workshopID: return "编号"
        case .sizeDescending: return "大小"
        }
    }
}

public enum LaunchAtLoginStatus: String, Sendable, Equatable {
    case enabled
    case requiresApproval
    case notRegistered
    case unavailable

    public var isEnabled: Bool {
        self == .enabled
    }

    public var detailMessage: String {
        switch self {
        case .enabled:
            return "已开启，登录 macOS 后自动启动 Kabe"
        case .requiresApproval:
            return "需要在「系统设置 → 通用 → 登录项」中允许 Kabe"
        case .notRegistered:
            return "未开启"
        case .unavailable:
            return "当前调试或未签名环境不支持注册登录项"
        }
    }
}

public actor PreviewImageCache {
    public static let shared = PreviewImageCache()

    private var cache: [String: CGImage] = [:]
    private var order: [String] = []
    private let maxEntries = 240

    public func thumbnail(for url: URL, maxPixelSize: Int = 560) -> CGImage? {
        let key = "\(url.standardizedFileURL.path(percentEncoded: false))#\(maxPixelSize)"
        if let existing = cache[key] {
            return existing
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        if order.count >= maxEntries {
            let evicted = order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        order.append(key)
        cache[key] = cgImage
        return cgImage
    }

    public func clear() {
        cache.removeAll()
        order.removeAll()
    }
}

public enum KabeActiveSheet: String, Identifiable, Sendable {
    case steamCMD
    case steamAccount

    public var id: String { rawValue }
}

@MainActor
@Observable
public final class KabeAppState {
    public var selectedSection: SidebarSection = .library
    public var items: [WorkshopItem] = []
    public var searchQuery: String = ""
    public var typeFilter: WallpaperTypeFilter = .all
    public var selectedTag: String?
    public var sortOrder: LibrarySortOrder = .title

    public var selectedItemID: String? {
        didSet {
            rebuildCurrentPropertySet()
        }
    }
    public var isInspectorPresented: Bool = false

    public var displays: [DisplayScreenInfo] = []
    public var selectedDisplayID: String?
    public var displayMode: WallpaperDisplayMode = .independent
    public var activeWallpapersByDisplay: [String: ActiveWallpaperReference] = [:]
    public var currentPropertySet: UserPropertySet?

    public var powerPolicy: PowerPolicy = .balanced
    public var assetsPath: URL?
    public var detectedOfficialAssetsPath: URL?
    public var customWorkshopPaths: [URL] = []
    public var defaultWorkshopPaths: [URL] = []
    public private(set) var favoriteWallpaperIDs: [String] = []
    public var hideDockIconWhenClosed: Bool = true
    public var playlist: WallpaperPlaylistConfig = .default
    public private(set) var launchAtLoginStatus: LaunchAtLoginStatus = .notRegistered
    public var launchAtLoginErrorMessage: String?

    public var metrics: PerformanceMetrics = .zero
    public var isPaused: Bool = false
    public var isMuted: Bool = false
    public var recentWallpaperIDs: [String] = []

    public var isScanning: Bool = false
    public var lastScanDate: Date?
    public var statusMessage: String?
    public var errorMessage: String?

    public let isControlCenterProcess: Bool
    public private(set) var daemonPID: Int32?
    public private(set) var screenSaverInstalled: Bool = false
    public private(set) var screenSaverBundleAvailable: Bool = false
    public var lockScreenWallpaperID: String = ""
    public var screenSaverStatusMessage: String?

    public var activeSheet: KabeActiveSheet?
    public var showingSteamCMDSheet: Bool {
        get { activeSheet == .steamCMD }
        set {
            if newValue {
                activeSheet = .steamCMD
            } else if activeSheet == .steamCMD {
                activeSheet = nil
            }
        }
    }
    public var steamCMDInput: String = ""
    public let workshopStore = SteamWorkshopStore()

    public func presentSteamAccountSheet() {
        workshopStore.refreshEngineAndSessionState()
        activeSheet = .steamAccount
    }

    public let builtinEffectCount: Int = BuiltinAssetsProvider.effectNames.count

    private let configStore: KabeConfigStore?
    private let runtimeBridge: any WallpaperRuntimeBridge
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored private var screenObserverTask: Task<Void, Never>?
    @ObservationIgnored private var activationTasksByDisplay: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var playlistRotationTask: Task<Void, Never>?
    @ObservationIgnored private var isMainWindowVisible = true
    @ObservationIgnored private var isMenuBarPopoverVisible = false

    public init(
        configStore: KabeConfigStore? = try? KabeConfigStore(),
        runtimeBridge: (any WallpaperRuntimeBridge)? = nil,
        isControlCenterProcess: Bool = false
    ) {
        self.isControlCenterProcess = isControlCenterProcess
        self.configStore = configStore
        self.runtimeBridge = runtimeBridge ?? LiveDesktopWallpaperBridge.makeDefault(configStore: configStore)

        let config = configStore?.configuration ?? KabeConfiguration()
        self.activeWallpapersByDisplay = config.activeWallpapersByDisplay
        self.powerPolicy = config.powerPolicy
        self.assetsPath = config.assetsPath
        self.customWorkshopPaths = config.customWorkshopPaths
        self.favoriteWallpaperIDs = config.favoriteWallpaperIDs
        self.hideDockIconWhenClosed = config.hideDockIconWhenClosed
        self.playlist = config.playlist
        self.defaultWorkshopPaths = WorkshopScanner.defaultWorkshopRoots()
        self.isPaused = self.runtimeBridge.isPaused
        self.isMuted = self.runtimeBridge.isMuted
        refreshLaunchAtLoginStatus()
        refreshScreenSaverStatus()
        self.lockScreenWallpaperID = UserDefaults(suiteName: "dev.blueberrycongee.kabe")?.string(forKey: "lockScreenWallpaperID") ?? ""

        self.recentWallpaperIDs = Array(
            NSOrderedSet(array: config.activeWallpapersByDisplay.values.map(\.wallpaperID)).compactMap { $0 as? String }
        )

        refreshScreens()
        if let ipcBridge = self.runtimeBridge as? IPCWallpaperRuntimeBridge {
            Task { [weak self] in
                guard let self, let snap = await ipcBridge.syncSnapshot() else { return }
                self.daemonPID = snap.daemonPID
                self.isPaused = snap.isPaused
                self.isMuted = snap.isMuted
                self.powerPolicy = snap.powerPolicy
                self.metrics = snap.metrics
            }
        } else if let live = self.runtimeBridge as? LiveDesktopWallpaperBridge {
            activeWallpapersByDisplay.removeAll()
            for display in displays {
                guard let ref = config.activeWallpapersByDisplay[display.id] else { continue }
                Task { [weak self] in
                    do {
                        try await live.restore(ref, onDisplay: display.id)
                        self?.activeWallpapersByDisplay[display.id] = ref
                    } catch is CancellationError {} catch {
                        self?.errorMessage = "Could not restore \(display.name): \(error.localizedDescription)"
                    }
                }
            }
        }
        refreshAssetDetection()
        startObservers()

        Task { [weak self] in
            await self?.scanLibrary()
            await self?.refreshMetrics()
        }
    }

    deinit {
        telemetryTask?.cancel()
        screenObserverTask?.cancel()
        playlistRotationTask?.cancel()
        activationTasksByDisplay.values.forEach { $0.cancel() }
    }

    // MARK: - Computed Properties

    public var selectedItem: WorkshopItem? {
        guard let selectedItemID else { return nil }
        return items.first { $0.id == selectedItemID }
    }

    public var availableTags: [String] {
        let tags = Set(items.flatMap(\.project.tags).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return tags.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var filteredItems: [WorkshopItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = items.filter { item in
            guard typeFilter.matches(item.project.type, isFavorite: isFavorite(item)) else { return false }
            if let selectedTag, !item.project.tags.contains(where: { $0.caseInsensitiveCompare(selectedTag) == .orderedSame }) {
                return false
            }
            if query.isEmpty { return true }
            if item.project.title.lowercased().contains(query) { return true }
            if item.id.lowercased().contains(query) { return true }
            if let author = item.project.author, author.lowercased().contains(query) { return true }
            if item.project.tags.contains(where: { $0.lowercased().contains(query) }) { return true }
            return false
        }

        switch sortOrder {
        case .title:
            return filtered.sorted { lhs, rhs in
                let lhsName = displayTitle(for: lhs)
                let rhsName = displayTitle(for: rhs)
                let cmp = lhsName.localizedCaseInsensitiveCompare(rhsName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id < rhs.id
            }
        case .workshopID:
            return filtered.sorted { lhs, rhs in
                if let l = UInt64(lhs.id), let r = UInt64(rhs.id), l != r { return l < r }
                return lhs.id.localizedCaseInsensitiveCompare(rhs.id) == .orderedAscending
            }
        case .sizeDescending:
            return filtered.sorted { lhs, rhs in
                if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
                return displayTitle(for: lhs).localizedCaseInsensitiveCompare(displayTitle(for: rhs)) == .orderedAscending
            }
        }
    }

    public var primaryDisplay: DisplayScreenInfo? {
        displays.first(where: \.isPrimary) ?? displays.first
    }

    public var recentItems: [WorkshopItem] {
        recentWallpaperIDs.compactMap { id in items.first { $0.id == id } }
    }

    public var usingBuiltinEffectsFallback: Bool {
        resolvedEffectiveAssetsPath == nil
    }

    public var resolvedEffectiveAssetsPath: URL? {
        if let assetsPath, FileManager.default.fileExists(atPath: assetsPath.path(percentEncoded: false)) {
            let scanner = WorkshopScanner(workshopRoots: [], assetsPaths: [assetsPath])
            if let valid = scanner.firstAvailableAssetsPath() {
                return valid
            }
        }
        return detectedOfficialAssetsPath
    }

    public func displayTitle(for item: WorkshopItem) -> String {
        let trimmed = item.project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Wallpaper #\(item.id)" : trimmed
    }

    public func assignedDisplays(for item: WorkshopItem) -> [DisplayScreenInfo] {
        displays.filter { activeWallpapersByDisplay[$0.id]?.wallpaperID == item.id }
    }

    public func item(for reference: ActiveWallpaperReference?) -> WorkshopItem? {
        guard let reference else { return nil }
        if let matched = items.first(where: { $0.id == reference.wallpaperID }) {
            return matched
        }
        if let dir = reference.directoryURL {
            return items.first(where: { $0.directoryURL.standardizedFileURL == dir.standardizedFileURL })
        }
        return nil
    }

    // MARK: - Actions

    public func refreshScreens() {
        displays = DisplayScreenInfo.currentScreens()
        if let selectedDisplayID, displays.contains(where: { $0.id == selectedDisplayID }) {
            return
        }
        selectedDisplayID = primaryDisplay?.id
    }

    public func refreshAssetDetection() {
        let scanner = WorkshopScanner(
            workshopRoots: [],
            assetsPaths: WorkshopScanner.defaultAssetsPaths(),
            additionalAssetsPaths: assetsPath.map { [$0] } ?? []
        )
        detectedOfficialAssetsPath = scanner.firstAvailableAssetsPath()
    }

    public func scanLibrary() async {
        guard !isScanning else { return }
        isScanning = true
        errorMessage = nil
        let customRoots = customWorkshopPaths
        let explicitAssets = assetsPath

        let result = await Task.detached(priority: .userInitiated) { () -> (items: [WorkshopItem], detectedAssets: URL?) in
            let scanner = WorkshopScanner(
                additionalWorkshopRoots: customRoots,
                additionalAssetsPaths: explicitAssets.map { [$0] } ?? []
            )
            return (scanner.scan(), scanner.firstAvailableAssetsPath())
        }.value

        items = result.items
        if detectedOfficialAssetsPath == nil {
            detectedOfficialAssetsPath = result.detectedAssets
        }
        lastScanDate = Date()
        isScanning = false

        if let selectedItemID, !items.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = items.first?.id
        } else if selectedItemID == nil, let firstActive = activeWallpapersByDisplay.values.first?.wallpaperID {
            self.selectedItemID = items.first(where: { $0.id == firstActive })?.id
        }
        rebuildCurrentPropertySet()
        updatePlaylistRotation()
        statusMessage = "已加载 \(items.count) 项壁纸"
    }

    public func selectItem(_ item: WorkshopItem?, openInspector: Bool = true) {
        selectedItemID = item?.id
        if item != nil && openInspector {
            isInspectorPresented = true
        } else if item == nil {
            isInspectorPresented = false
        }
    }

    public func importFolder(url: URL) async {
        let standardized = url.standardizedFileURL
        let scanner = WorkshopScanner(workshopRoots: [standardized])

        if let singleItem = try? scanner.scanItem(at: standardized) {
            let parentRoot = standardized.deletingLastPathComponent()
            if !defaultWorkshopPaths.contains(parentRoot) && !customWorkshopPaths.contains(parentRoot) {
                addCustomWorkshopPath(parentRoot, rescan: false)
            }
            if let idx = items.firstIndex(where: { $0.id == singleItem.id }) {
                items[idx] = singleItem
            } else {
                items.append(singleItem)
            }
            selectItem(singleItem, openInspector: true)
            statusMessage = "已导入「\(displayTitle(for: singleItem))」"
            return
        }

        let scanned = scanner.scan()
        if !scanned.isEmpty {
            addCustomWorkshopPath(standardized, rescan: false)
            await scanLibrary()
            if let first = scanned.first {
                selectItem(first, openInspector: true)
            }
            statusMessage = "已导入 \(scanned.count) 项壁纸"
        } else {
            errorMessage = "在「\(standardized.lastPathComponent)」中未找到 project.json"
        }
    }

    public func isFavorite(_ item: WorkshopItem) -> Bool {
        favoriteWallpaperIDs.contains(item.id)
    }

    public func toggleFavorite(_ item: WorkshopItem) {
        let newValue = !isFavorite(item)
        if newValue {
            favoriteWallpaperIDs.append(item.id)
        } else {
            favoriteWallpaperIDs.removeAll { $0 == item.id }
        }
        _ = try? configStore?.update { config in
            config.setFavoriteWallpaper(newValue, id: item.id)
        }
        statusMessage = newValue ? "已收藏「\(displayTitle(for: item))」" : "已取消收藏「\(displayTitle(for: item))」"
        updatePlaylistRotation()
    }

    public var favoriteItemCount: Int {
        items.filter { isFavorite($0) }.count
    }

    public var playlistCandidateCount: Int {
        playlistCandidates.count
    }

    public func updateHideDockIconWhenClosed(_ hideDockIcon: Bool) {
        guard hideDockIconWhenClosed != hideDockIcon else { return }
        hideDockIconWhenClosed = hideDockIcon
        _ = try? configStore?.update { config in
            config.hideDockIconWhenClosed = hideDockIcon
        }
        KabeAppDelegate.refreshActivationPolicy()
    }

    public func updatePlaylist(_ updated: WallpaperPlaylistConfig) {
        var normalized = updated
        normalized.setIntervalMinutes(updated.intervalMinutes)
        playlist = normalized
        _ = try? configStore?.update { config in
            config.playlist = normalized
        }
        updatePlaylistRotation()
    }

    public func applyNextWallpaper() {
        let candidates = playlistCandidates
        guard let next = nextPlaylistItem(from: candidates) else {
            statusMessage = playlist.favoritesOnly ? "没有可切换的收藏壁纸" : "没有可切换的壁纸"
            return
        }
        applyWallpaper(next, toDisplay: nil)
    }

    public func applyRandomWallpaper() {
        let candidates = playlistCandidates
        guard !candidates.isEmpty else {
            statusMessage = playlist.favoritesOnly ? "没有可切换的收藏壁纸" : "没有可切换的壁纸"
            return
        }

        let currentID = activeWallpaperIDForRotation
        let pool = candidates.count > 1 ? candidates.filter { $0.id != currentID } : candidates
        guard let random = pool.randomElement() else { return }
        if candidates.count == 1, currentID == random.id {
            statusMessage = "当前仅有一张开启动壁纸"
            return
        }
        applyWallpaper(random, toDisplay: nil)
    }

    public func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        isMainWindowVisible = visible
        updateTelemetryPolling()
        if visible {
            Task { [weak self] in
                await self?.refreshMetrics()
            }
        }
    }

    public func setMenuBarPopoverVisible(_ visible: Bool) {
        guard isMenuBarPopoverVisible != visible else { return }
        isMenuBarPopoverVisible = visible
        updateTelemetryPolling()
        if visible {
            Task { [weak self] in
                await self?.refreshMetrics()
            }
        }
    }

    public func refreshLaunchAtLoginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLoginStatus = .enabled
        case .requiresApproval:
            launchAtLoginStatus = .requiresApproval
        case .notRegistered:
            launchAtLoginStatus = .notRegistered
        case .notFound:
            launchAtLoginStatus = .unavailable
        @unknown default:
            launchAtLoginStatus = .unavailable
        }
    }

    public func setLaunchAtLoginEnabled(_ enabled: Bool) {
        launchAtLoginErrorMessage = nil
        do {
            let service = SMAppService.mainApp
            if enabled {
                if service.status == .requiresApproval {
                    openLoginItemsSettings()
                } else if service.status != .enabled {
                    try service.register()
                }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
        } catch {
            launchAtLoginErrorMessage = "无法\(enabled ? "开启" : "关闭")开机自动启动：\(error.localizedDescription)。调试、未签名或未正确安装为 .app 的版本可能不支持注册登录项。"
        }
        refreshLaunchAtLoginStatus()
    }

    public func openLoginItemsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    public func updateProperty(_ value: UserPropertyValue, for key: String) {
        guard let item = selectedItem, var propertySet = currentPropertySet else { return }
        do {
            try propertySet.setValue(value, for: key)
            currentPropertySet = propertySet
            _ = try? configStore?.update { config in
                config.setPropertyOverride(value, key: key, wallpaperID: item.id)
            }
            let effective = propertySet.effectiveValues
            Task { [weak self] in
                await self?.runtimeBridge.updateUserProperties(effective, forWallpaper: item.id, onDisplay: nil)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func resetSelectedProperties() {
        guard let item = selectedItem, var propertySet = currentPropertySet else { return }
        propertySet.removeAllOverrides()
        currentPropertySet = propertySet
        _ = try? configStore?.update { config in
            config.clearPropertyOverrides(for: item.id)
        }
        let effective = propertySet.effectiveValues
        Task { [weak self] in
            await self?.runtimeBridge.updateUserProperties(effective, forWallpaper: item.id, onDisplay: nil)
        }
        statusMessage = "已重置「\(displayTitle(for: item))」属性"
    }

    public func applyWallpaper(_ item: WorkshopItem, toDisplay explicitDisplayID: String? = nil) {
        let targetDisplays: [DisplayScreenInfo]
        if let explicitDisplayID, let match = displays.first(where: { $0.id == explicitDisplayID }) {
            targetDisplays = [match]
        } else {
            switch displayMode {
            case .independent:
                if let primary = primaryDisplay {
                    targetDisplays = [primary]
                } else {
                    targetDisplays = []
                }
            case .mirror, .span:
                targetDisplays = displays
            }
        }

        guard !targetDisplays.isEmpty else {
            errorMessage = "未检测到可用显示器"
            return
        }

        let overrides = configStore?.configuration.propertyOverrides(for: item.id) ?? [:]
        let propSet = UserPropertySet(project: item.project, overrides: overrides)
        let effectiveProps = propSet.effectiveValues
        let ref = ActiveWallpaperReference(wallpaperID: item.id, directoryURL: item.directoryURL)

        if isPaused {
            isPaused = false
        }
        updatePlaylistRotation()

        for screen in targetDisplays {
            activationTasksByDisplay[screen.id]?.cancel()
            activationTasksByDisplay[screen.id] = Task { [weak self] in
                guard let self else { return }
                await self.runtimeBridge.setPaused(false)
                do {
                    try Task.checkCancellation()
                    try await self.runtimeBridge.activateWallpaper(item, onDisplay: screen.id, properties: effectiveProps)
                    try Task.checkCancellation()
                    self.activeWallpapersByDisplay[screen.id] = ref
                    self.recordRecent(item.id)
                    self.errorMessage = nil
                    self.statusMessage = "已应用「\(self.displayTitle(for: item))」"
                } catch is CancellationError {} catch {
                    if !Task.isCancelled {
                        self.errorMessage = "无法应用到 \(screen.name)：\(error.localizedDescription)"
                    }
                }
                await self.refreshMetrics()
            }
        }
    }

    public func clearWallpaper(onDisplay displayID: String) {
        activeWallpapersByDisplay.removeValue(forKey: displayID)
        Task { [weak self] in
            guard let self else { return }
            await self.runtimeBridge.stopWallpaper(onDisplay: displayID)
            await self.refreshMetrics()
        }
    }

    public func clearAllWallpapers() {
        activeWallpapersByDisplay.removeAll()
        Task { [weak self] in
            guard let self else { return }
            await self.runtimeBridge.stopAllWallpapers()
            await self.refreshMetrics()
        }
        statusMessage = "已清除所有桌面壁纸"
    }

    public func togglePaused() {
        isPaused.toggle()
        updatePlaylistRotation()
        let next = isPaused
        Task { [weak self] in
            guard let self else { return }
            await self.runtimeBridge.setPaused(next)
            await self.refreshMetrics()
        }
    }

    public func toggleMuted() {
        isMuted.toggle()
        let next = isMuted
        Task { [weak self] in
            await self?.runtimeBridge.setMuted(next)
        }
    }

    public func updatePowerPolicy(_ updated: PowerPolicy) {
        powerPolicy = updated
        Task { [weak self] in
            guard let self else { return }
            await self.runtimeBridge.applyPowerPolicy(updated)
            await self.refreshMetrics()
        }
    }

    public func setAssetsPath(_ url: URL?) {
        let standardized = url?.standardizedFileURL
        assetsPath = standardized
        _ = try? configStore?.update { config in
            config.assetsPath = standardized
        }
        refreshAssetDetection()
        if let ipc = runtimeBridge as? IPCWallpaperRuntimeBridge {
            Task { await ipc.sendAssetsPath(standardized?.path(percentEncoded: false)) }
        }
    }

    public static var screenSaverInstallURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Screen Savers/Kabe.saver", isDirectory: true)
    }

    public static var bundledScreenSaverURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("KabeScreenSaver.saver", isDirectory: true),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    public func refreshScreenSaverStatus() {
        screenSaverBundleAvailable = Self.bundledScreenSaverURL != nil
        screenSaverInstalled = FileManager.default.fileExists(atPath: Self.screenSaverInstallURL.path)
    }

    public func installScreenSaver() {
        guard let source = Self.bundledScreenSaverURL else {
            screenSaverStatusMessage = "当前运行环境未包含 KabeScreenSaver.saver（请使用正式构建的 Kabe.app）"
            return
        }
        let destination = Self.screenSaverInstallURL
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: source, to: destination)
            refreshScreenSaverStatus()
            screenSaverStatusMessage = "已安装到 ~/Library/Screen Savers/Kabe.saver，在「系统设置 → 屏幕保护程序」选择 Kabe 即可用于锁屏"
        } catch {
            screenSaverStatusMessage = "安装失败：\(error.localizedDescription)"
        }
    }

    public func uninstallScreenSaver() {
        let destination = Self.screenSaverInstallURL
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            refreshScreenSaverStatus()
            screenSaverStatusMessage = "已移除锁屏/屏保扩展"
        } catch {
            screenSaverStatusMessage = "卸载失败：\(error.localizedDescription)"
        }
    }

    public func openScreenSaverSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public func setLockScreenWallpaperID(_ id: String) {
        lockScreenWallpaperID = id
        let suite = UserDefaults(suiteName: "dev.blueberrycongee.kabe")
        if id.isEmpty {
            suite?.removeObject(forKey: "lockScreenWallpaperID")
        } else {
            suite?.set(id, forKey: "lockScreenWallpaperID")
        }
    }

    public func addCustomWorkshopPath(_ url: URL, rescan: Bool = true) {
        let standardized = url.standardizedFileURL
        guard !customWorkshopPaths.contains(standardized) else { return }
        customWorkshopPaths.append(standardized)
        _ = try? configStore?.update { config in
            config.customWorkshopPaths = customWorkshopPaths
        }
        if rescan {
            Task { [weak self] in
                await self?.scanLibrary()
            }
        }
    }

    public func removeCustomWorkshopPath(_ url: URL) {
        customWorkshopPaths.removeAll { $0 == url.standardizedFileURL }
        _ = try? configStore?.update { config in
            config.customWorkshopPaths = customWorkshopPaths
        }
        Task { [weak self] in
            await self?.scanLibrary()
        }
    }

    public func refreshMetrics() async {
        metrics = await runtimeBridge.currentMetrics()
    }

    public func makeIPCSnapshot() async -> KabeIPCWallpaperSnapshot {
        let currentMetrics = await runtimeBridge.currentMetrics()
        metrics = currentMetrics
        var activeIDs: [UInt32: String] = [:]
        for (displayStr, ref) in activeWallpapersByDisplay {
            if let numeric = UInt32(displayStr) {
                activeIDs[numeric] = ref.wallpaperID
            }
        }
        let ipcDisplays = displays.map {
            KabeIPCDisplayInfo(
                id: $0.displayID,
                name: $0.name,
                width: $0.pixelWidth,
                height: $0.pixelHeight,
                scaleFactor: Double($0.scaleFactor),
                isMain: $0.isPrimary
            )
        }
        let mode: KabeIPCDisplayAssignmentMode
        switch displayMode {
        case .independent: mode = .independent
        case .mirror: mode = .clone
        case .span: mode = .span
        }
        return KabeIPCWallpaperSnapshot(
            activeWallpaperIDs: activeIDs,
            displays: ipcDisplays,
            assignmentMode: mode,
            powerPolicy: powerPolicy,
            isPaused: isPaused,
            isMuted: isMuted,
            metrics: currentMetrics,
            assetsPath: assetsPath?.path(percentEncoded: false),
            daemonPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    public func handleIPCRequest(
        _ request: KabeIPCRequest,
        onOpenMainWindow: @escaping @MainActor () -> Void
    ) async -> KabeIPCResponse {
        switch request {
        case .ping:
            return .pong(pid: ProcessInfo.processInfo.processIdentifier)
        case .getSnapshot:
            return .snapshot(await makeIPCSnapshot())
        case .applyWallpaper(let dirPath, let wallpaperID, let displayID):
            let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
            let projectURL = dirURL.appendingPathComponent("project.json")
            guard let project = try? WallpaperProject(contentsOf: projectURL) else {
                return .error("Invalid wallpaper at \(dirPath)")
            }
            let item = items.first(where: { $0.id == wallpaperID }) ?? WorkshopItem(
                id: wallpaperID,
                directoryURL: dirURL,
                project: project,
                previewURL: project.preview.map { dirURL.appendingPathComponent($0) },
                sizeBytes: 0
            )
            let targetDisplayID = displayID.map(String.init) ?? selectedDisplayID ?? displays.first?.id
            guard let targetDisplayID else {
                return .error("No active display")
            }
            let overrides = configStore?.configuration.propertyOverrides(for: item.id) ?? [:]
            let effective = UserPropertySet(project: item.project, overrides: overrides).effectiveValues
            do {
                try await runtimeBridge.activateWallpaper(item, onDisplay: targetDisplayID, properties: effective)
                let ref = ActiveWallpaperReference(wallpaperID: item.id, directoryURL: item.directoryURL)
                activeWallpapersByDisplay[targetDisplayID] = ref
                recordRecent(item.id)
                if !items.contains(where: { $0.id == item.id }) {
                    await scanLibrary()
                }
                return .snapshot(await makeIPCSnapshot())
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .error(error.localizedDescription)
            }
        case .stopWallpaper(let displayID):
            if let displayID {
                let key = String(displayID)
                activeWallpapersByDisplay.removeValue(forKey: key)
                await runtimeBridge.stopWallpaper(onDisplay: key)
            } else {
                activeWallpapersByDisplay.removeAll()
                await runtimeBridge.stopAllWallpapers()
            }
            return .ok
        case .setDisplayAssignmentMode(let mode):
            switch mode {
            case .independent: displayMode = .independent
            case .clone: displayMode = .mirror
            case .span: displayMode = .span
            }
            return .ok
        case .updateUserProperties(let wallpaperID, let values, let displayID):
            await runtimeBridge.updateUserProperties(values, forWallpaper: wallpaperID, onDisplay: displayID.map(String.init))
            return .ok
        case .updatePowerPolicy(let policy):
            powerPolicy = policy
            await runtimeBridge.applyPowerPolicy(policy)
            return .ok
        case .setPaused(let paused):
            isPaused = paused
            await runtimeBridge.setPaused(paused)
            return .ok
        case .setMuted(let muted):
            isMuted = muted
            await runtimeBridge.setMuted(muted)
            return .ok
        case .setAssetsPath(let path):
            setAssetsPath(path.map { URL(fileURLWithPath: $0, isDirectory: true) })
            return .ok
        case .openMainWindow:
            onOpenMainWindow()
            return .ok
        }
    }

    // MARK: - SteamCMD Helper

    public nonisolated static func extractWorkshopID(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy(\.isNumber) {
            return trimmed
        }
        if let components = URLComponents(string: trimmed),
           let idItem = components.queryItems?.first(where: { $0.name.lowercased() == "id" }),
           let value = idItem.value,
           !value.isEmpty,
           value.allSatisfy(\.isNumber) {
            return value
        }
        let pattern = #"(\d{6,12})"#
        if let range = trimmed.range(of: pattern, options: .regularExpression) {
            return String(trimmed[range])
        }
        return nil
    }

    public nonisolated static func steamCMDCommand(for input: String) -> String {
        let workshopID = extractWorkshopID(from: input) ?? "<WORKSHOP_ID>"
        return "steamcmd +login anonymous +workshop_download_item 431960 \(workshopID) +quit"
    }

    // MARK: - Property Label Sanitization

    private nonisolated static let knownPropertyKeyLabels: [String: String] = [
        "ui_browse_properties_scheme_color": "主题色",
        "ui_browse_properties_alignment": "对齐方式",
        "ui_browse_properties_playback_rate": "播放速度",
        "ui_browse_properties_volume": "音量",
        "ui_browse_properties_audio_recording": "音频响应",
        "ui_browse_properties_custom_image": "自定义图片",
    ]

    private nonisolated static let noisePropertyTokens: [String] = [
        "made by",
        "created by",
        "art by",
        "artwork by",
        "animated by",
        "animation by",
        "wallpaper by",
        "music by",
        "author:",
        "creator:",
        "credits",
        "copyright",
        "©",
        "patreon",
        "ko-fi",
        "buymeacoffee",
        "paypal",
        "donate",
        "discord.gg",
        "steamcommunity.com",
        "twitter.com",
        "x.com/",
        "pixiv",
        "bilibili",
        "youtube.com",
        "twitch.tv",
        "instagram.com",
        "follow me",
        "subscribe",
        "support me",
    ]

    /// Strips dirty HTML tags/entities and maps Wallpaper Engine internal tokens to clean UI labels.
    public nonisolated static func cleanPropertyLabel(_ raw: String) -> String {
        let initialTrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !initialTrimmed.isEmpty else { return "" }

        if let mapped = knownPropertyKeyLabels[initialTrimmed.lowercased()] {
            return mapped
        }

        var text = initialTrimmed
        // Preserve separation where block/break tags appear before stripping markup.
        text = text.replacingOccurrences(
            of: #"(?i)<\s*(br|hr)\s*/?\s*>|</\s*(p|div|li|h[1-6]|tr)\s*>"#,
            with: " ",
            options: .regularExpression
        )
        // Remove all HTML tags such as <hr>, <h4>, <b>, <a href=...>, <li>, etc.
        text = text.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: "",
            options: .regularExpression
        )

        text = decodeHTMLEntities(in: text)

        // Collapse whitespace and trim stray bullet/divider characters at edges.
        text = text.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)

        let bulletTrimmed = text.replacingOccurrences(
            of: #"^[\-\*•·]+\s+"#,
            with: "",
            options: .regularExpression
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)

        if let mapped = knownPropertyKeyLabels[bulletTrimmed.lowercased()] {
            return mapped
        }
        return bulletTrimmed
    }

    /// Returns true when a Workshop property is pure HTML divider, credit link, or footer noise.
    public nonisolated static func shouldHideProperty(
        _ definition: UserProperty,
        cleanedLabel: String,
        cleanedValue: String? = nil
    ) -> Bool {
        if definition.type == .group {
            return !containsMeaningfulText(cleanedLabel)
        }

        guard definition.type == .text && !definition.editable else {
            return false
        }

        let rawText = definition.text ?? ""
        let rawValue: String = {
            if case .string(let s)? = definition.value { return s }
            return ""
        }()
        let combinedRaw = (rawText + " " + rawValue).lowercased()

        if combinedRaw.contains("<a ") || combinedRaw.contains("href=")
            || combinedRaw.contains("http://") || combinedRaw.contains("https://") {
            return true
        }

        let cleanVal = cleanedValue.map { cleanPropertyLabel($0) } ?? ""
        if !containsMeaningfulText(cleanedLabel) && !containsMeaningfulText(cleanVal) {
            return true
        }

        let combinedClean = (cleanedLabel + " " + cleanVal).lowercased()
        if noisePropertyTokens.contains(where: { combinedClean.contains($0) }) {
            return true
        }

        return false
    }

    private nonisolated static func containsMeaningfulText(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            CharacterSet.alphanumerics.contains(scalar) || (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF)
        }
    }

    private nonisolated static func decodeHTMLEntities(in input: String) -> String {
        var result = input
        let namedEntities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&ndash;", "–"),
            ("&mdash;", "—"),
            ("&bull;", "•"),
            ("&copy;", "©"),
        ]
        for (entity, replacement) in namedEntities {
            result = result.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }

        // Decode decimal (&#123;) and hex (&#x1A;) numeric entities.
        guard let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9a-fA-F]+);"#) else {
            return result
        }
        let nsString = result as NSString
        let matches = regex.matches(in: result, range: NSRange(location: 0, length: nsString.length))
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2 else { continue }
            let token = nsString.substring(with: match.range(at: 1))
            let codePoint: UInt32?
            if token.lowercased().hasPrefix("x") {
                codePoint = UInt32(token.dropFirst(), radix: 16)
            } else {
                codePoint = UInt32(token, radix: 10)
            }
            if let codePoint, let scalar = UnicodeScalar(codePoint) {
                let replacement = String(scalar)
                result = (result as NSString).replacingCharacters(in: match.range, with: replacement)
            }
        }
        return result
    }

    // MARK: - Private

    private func rebuildCurrentPropertySet() {
        guard let item = selectedItem else {
            currentPropertySet = nil
            return
        }
        let overrides = configStore?.configuration.propertyOverrides(for: item.id) ?? [:]
        currentPropertySet = UserPropertySet(project: item.project, overrides: overrides)
    }

    private func recordRecent(_ wallpaperID: String) {
        recentWallpaperIDs.removeAll { $0 == wallpaperID }
        recentWallpaperIDs.insert(wallpaperID, at: 0)
        if recentWallpaperIDs.count > 8 {
            recentWallpaperIDs = Array(recentWallpaperIDs.prefix(8))
        }
    }

    private var playlistCandidates: [WorkshopItem] {
        let playableItems = items.filter { item in
            item.project.type == .scene || item.project.type == .video || item.project.type == .web
        }
        guard playlist.favoritesOnly else { return playableItems }
        return playableItems.filter { isFavorite($0) }
    }

    private var activeWallpaperIDForRotation: String? {
        if let primary = primaryDisplay,
           let reference = activeWallpapersByDisplay[primary.id] {
            return reference.wallpaperID
        }
        return activeWallpapersByDisplay.values.first?.wallpaperID
    }

    private func nextPlaylistItem(from candidates: [WorkshopItem]) -> WorkshopItem? {
        guard !candidates.isEmpty else { return nil }
        let currentID = activeWallpaperIDForRotation
        if candidates.count == 1 {
            return candidates[0].id == currentID ? nil : candidates[0]
        }
        guard let currentID,
              let currentIndex = candidates.firstIndex(where: { $0.id == currentID }) else {
            return candidates.first
        }
        return candidates[(currentIndex + 1) % candidates.count]
    }

    private func advancePlaylistForRotation() {
        if playlist.shuffle {
            applyRandomWallpaper()
        } else {
            applyNextWallpaper()
        }
    }

    private func updatePlaylistRotation() {
        playlistRotationTask?.cancel()
        playlistRotationTask = nil

        guard playlist.enabled, !isPaused, playlistCandidates.count > 1 else { return }
        let intervalSeconds = max(1, playlist.intervalMinutes) * 60
        playlistRotationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled, let self else { break }
                guard self.playlist.enabled, !self.isPaused, self.playlistCandidates.count > 1 else { break }
                self.advancePlaylistForRotation()
            }
        }
    }

    private func updateTelemetryPolling() {
        let shouldPoll = isMainWindowVisible || isMenuBarPopoverVisible
        guard shouldPoll else {
            telemetryTask?.cancel()
            telemetryTask = nil
            return
        }
        guard telemetryTask == nil else { return }
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                await self.refreshMetrics()
            }
        }
    }

    private func startObservers() {
        screenObserverTask = Task { [weak self] in
            let stream = NotificationCenter.default.notifications(
                named: NSApplication.didChangeScreenParametersNotification
            )
            for await _ in stream {
                guard !Task.isCancelled, let self else { break }
                self.refreshScreens()
            }
        }
        updateTelemetryPolling()
    }
}
