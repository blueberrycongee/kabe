import AppKit
import Foundation
import ImageIO
import KabeCore
import KabeShader
import Observation

public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case library
    case displays
    case performance

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .library: return "Library"
        case .displays: return "Displays"
        case .performance: return "Engine & Power"
        }
    }

    public var systemImage: String {
        switch self {
        case .library: return "square.grid.2x2"
        case .displays: return "display.2"
        case .performance: return "gauge.with.dots.needle.33percent"
        }
    }
}

public enum WallpaperTypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case scene
    case video
    case web

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .scene: return "Scene"
        case .video: return "Video"
        case .web: return "Web"
        }
    }

    public func matches(_ type: WallpaperType) -> Bool {
        switch self {
        case .all: return true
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
        case .title: return "Title"
        case .workshopID: return "Workshop ID"
        case .sizeDescending: return "Size (Largest)"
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

    public var metrics: PerformanceMetrics = .zero
    public var isPaused: Bool = false
    public var isMuted: Bool = false
    public var recentWallpaperIDs: [String] = []

    public var isScanning: Bool = false
    public var lastScanDate: Date?
    public var statusMessage: String?
    public var errorMessage: String?

    public var showingSteamCMDSheet: Bool = false
    public var steamCMDInput: String = ""

    public let builtinEffectCount: Int = BuiltinAssetsProvider.effectNames.count

    private let configStore: KabeConfigStore?
    private let runtimeBridge: any WallpaperRuntimeBridge
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored private var screenObserverTask: Task<Void, Never>?

    public init(
        configStore: KabeConfigStore? = try? KabeConfigStore(),
        runtimeBridge: (any WallpaperRuntimeBridge)? = nil
    ) {
        self.configStore = configStore
        self.runtimeBridge = runtimeBridge ?? LiveDesktopWallpaperBridge.makeDefault(configStore: configStore)

        let config = configStore?.configuration ?? KabeConfiguration()
        self.activeWallpapersByDisplay = config.activeWallpapersByDisplay
        self.powerPolicy = config.powerPolicy
        self.assetsPath = config.assetsPath
        self.customWorkshopPaths = config.customWorkshopPaths
        self.defaultWorkshopPaths = WorkshopScanner.defaultWorkshopRoots()
        self.isPaused = self.runtimeBridge.isPaused
        self.isMuted = self.runtimeBridge.isMuted

        self.recentWallpaperIDs = Array(
            NSOrderedSet(array: config.activeWallpapersByDisplay.values.map(\.wallpaperID)).compactMap { $0 as? String }
        )

        refreshScreens()
        if let live = self.runtimeBridge as? LiveDesktopWallpaperBridge {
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
            guard typeFilter.matches(item.project.type) else { return false }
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
        statusMessage = "Found \(items.count) wallpaper\(items.count == 1 ? "" : "s")"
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
            statusMessage = "Imported \"\(displayTitle(for: singleItem))\""
            return
        }

        let scanned = scanner.scan()
        if !scanned.isEmpty {
            addCustomWorkshopPath(standardized, rescan: false)
            await scanLibrary()
            if let first = scanned.first {
                selectItem(first, openInspector: true)
            }
            statusMessage = "Added folder with \(scanned.count) wallpaper\(scanned.count == 1 ? "" : "s")"
        } else {
            errorMessage = "No project.json found in \(standardized.lastPathComponent)."
        }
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
        statusMessage = "Reset properties for \"\(displayTitle(for: item))\""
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
            errorMessage = "No active display detected."
            return
        }

        let overrides = configStore?.configuration.propertyOverrides(for: item.id) ?? [:]
        let propSet = UserPropertySet(project: item.project, overrides: overrides)
        let effectiveProps = propSet.effectiveValues
        let ref = ActiveWallpaperReference(wallpaperID: item.id, directoryURL: item.directoryURL)

        if isPaused {
            isPaused = false
        }

        for screen in targetDisplays {
            Task { [weak self] in
                guard let self else { return }
                await self.runtimeBridge.setPaused(false)
                do {
                    try await self.runtimeBridge.activateWallpaper(item, onDisplay: screen.id, properties: effectiveProps)
                    self.activeWallpapersByDisplay[screen.id] = ref
                    self.recordRecent(item.id)
                    self.statusMessage = "Applied \"\(self.displayTitle(for: item))\" to \(screen.name)"
                } catch is CancellationError {} catch {
                    self.errorMessage = "Could not apply to \(screen.name): \(error.localizedDescription)"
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
        statusMessage = "Cleared all display wallpapers"
    }

    public func togglePaused() {
        isPaused.toggle()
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

        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                await self.refreshMetrics()
            }
        }
    }
}
