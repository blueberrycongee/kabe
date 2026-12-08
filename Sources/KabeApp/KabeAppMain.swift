import AppKit
import KabeCore
import SwiftUI

extension Notification.Name {
    static let kabeOpenMainWindowRequested = Notification.Name("KabeOpenMainWindowRequested")
}

@MainActor
public final class KabeAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static weak var shared: KabeAppDelegate?
    private static weak var appState: KabeAppState?
    static let isControlCenterProcess: Bool = CommandLine.arguments.contains("--control-center")
    static let forceInProcessUI: Bool = CommandLine.arguments.contains("--in-process")

    private var mainWindowController: NSWindowController?
    private var mainWindowOpen = false
    private var mainWindowVisible = false
    private var ipcServer: KabeIPCServer?
    private var controlCenterProcess: Process?
    private var terminationObserver: (any NSObjectProtocol)?

    public override init() {
        super.init()
        Self.shared = self
    }

    static func attach(appState: KabeAppState) {
        self.appState = appState
    }

    static func refreshActivationPolicy() {
        guard let delegate = Self.shared ?? (NSApp.delegate as? KabeAppDelegate) else { return }
        delegate.updateActivationPolicy()
    }

    static func activateForMainWindowPresentation() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
    }

    static func presentMainWindow() {
        guard let delegate = Self.shared ?? (NSApp.delegate as? KabeAppDelegate) else {
            activateForMainWindowPresentation()
            return
        }
        delegate.presentMainWindowInternal()
    }

    private var shouldUseOutOfProcessControlCenter: Bool {
        guard !Self.isControlCenterProcess, !Self.forceInProcessUI else { return false }
        guard let execURL = Bundle.main.executableURL,
              Bundle.main.bundleURL.pathExtension == "app",
              FileManager.default.isExecutableFile(atPath: execURL.path) else {
            return false
        }
        return ipcServer?.isRunning == true
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if Self.isControlCenterProcess {
            presentMainWindowInProcess()
            return
        }

        // Single-instance guard: if a Kabe engine daemon is already running, hand off and exit cleanly.
        let probeClient = KabeIPCClient()
        if !Self.forceInProcessUI, probeClient.isServerReachable(timeout: 0.25) {
            Task {
                _ = try? await probeClient.send(.openMainWindow, timeout: 1.0)
                NSApp.terminate(nil)
            }
            return
        }

        startIPCServerIfNeeded()
        updateActivationPolicy()
        presentMainWindowInternal()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
            terminationObserver = nil
        }
        if let child = controlCenterProcess, child.isRunning {
            child.terminate()
        }
        controlCenterProcess = nil
        ipcServer?.stop()
        ipcServer = nil
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Desktop wallpaper windows are always visible NSWindows, so `hasVisibleWindows`
        // is true even when the control-center window is closed. Always surface the main window.
        presentMainWindowInternal()
        return false
    }

    private func startIPCServerIfNeeded() {
        guard ipcServer == nil else { return }
        let server = KabeIPCServer { request in
            await MainActor.run {
                KabeAppDelegate.sharedIPCDispatch(request)
            }.value
        }
        do {
            try server.start()
            ipcServer = server
        } catch {
            // Non-fatal: fall back to in-process window mode if socket cannot bind.
            ipcServer = nil
        }
    }

    private static func sharedIPCDispatch(_ request: KabeIPCRequest) -> Task<KabeIPCResponse, Never> {
        Task { @MainActor in
            guard let state = Self.appState else {
                return .error("Kabe engine state unavailable")
            }
            return await state.handleIPCRequest(request) {
                Self.presentMainWindow()
            }
        }
    }

    private func presentMainWindowInternal() {
        if Self.isControlCenterProcess {
            presentMainWindowInProcess()
            return
        }
        if shouldUseOutOfProcessControlCenter {
            launchOrFocusOutOfProcessControlCenter()
            return
        }
        presentMainWindowInProcess()
    }

    private func launchOrFocusOutOfProcessControlCenter() {
        // Dismiss the MenuBarExtra popover before activating the separate Control Center process.
        let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        if let keyWindow = NSApp.keyWindow, keyWindow.level != desktopLevel {
            keyWindow.orderOut(nil)
        }

        if let child = controlCenterProcess, child.isRunning {
            if let running = NSRunningApplication(processIdentifier: child.processIdentifier) {
                running.activate(options: [.activateAllWindows])
            }
            return
        }

        guard let execURL = Bundle.main.executableURL else {
            presentMainWindowInProcess()
            return
        }
        let process = Process()
        process.executableURL = execURL
        process.arguments = ["--control-center"]
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.controlCenterProcess = nil
                self?.mainWindowOpen = false
                self?.updateActivationPolicy()
            }
        }
        do {
            try process.run()
            controlCenterProcess = process
            mainWindowOpen = true
            updateActivationPolicy()
        } catch {
            presentMainWindowInProcess()
        }
    }

    private func ensureMainWindow() -> NSWindow? {
        if let existing = mainWindowController?.window {
            return existing
        }
        guard let appState = Self.appState else { return nil }
        let rootView = ControlCenterRootView(state: appState)
            .frame(minWidth: 960, minHeight: 620)
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("KabeMainWindow")
        window.title = "Kabe"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 960, height: 620)
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.center()
        window.setFrameAutosaveName("KabeMainWindow")
        window.contentViewController = hostingController
        window.delegate = self
        mainWindowController = NSWindowController(window: window)
        return window
    }

    private func presentMainWindowInProcess() {
        mainWindowOpen = true
        Self.activateForMainWindowPresentation()

        // Dismiss the MenuBarExtra popover if it is currently key so macOS hands focus to the main window.
        let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        if let keyWindow = NSApp.keyWindow,
           keyWindow !== mainWindowController?.window,
           keyWindow.level != desktopLevel {
            keyWindow.orderOut(nil)
        }

        guard let window = ensureMainWindow() else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        mainWindowController?.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        markMainWindowVisible(true)

        // Reinforce focus on the next runloop turn after MenuBarExtra finishes dismissing.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            Self.activateForMainWindowPresentation()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            self.markMainWindowVisible(true)
        }
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindowController?.window else { return }
        markMainWindowVisible(true)
    }

    public func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindowController?.window else { return }
        mainWindowOpen = false
        markMainWindowVisible(false)
        if Self.isControlCenterProcess {
            // Dedicated UI process exits immediately when closed so macOS reclaims 100% of SwiftUI/WKWebView RAM.
            Task { await PreviewImageCache.shared.clear() }
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        } else {
            // In single-process fallback mode, tear down the hosting view and thumbnail cache on close.
            mainWindowController?.window?.contentViewController = nil
            mainWindowController = nil
            Task { await PreviewImageCache.shared.clear() }
        }
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindowController?.window else { return }
        markMainWindowVisible(false)
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindowController?.window else { return }
        markMainWindowVisible(true)
    }

    private func markMainWindowVisible(_ visible: Bool) {
        if visible {
            mainWindowOpen = true
        }
        mainWindowVisible = visible
        Self.appState?.setMainWindowVisible(visible)
        updateActivationPolicy()
    }

    private func updateActivationPolicy() {
        if Self.isControlCenterProcess {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            return
        }
        if shouldUseOutOfProcessControlCenter {
            // Engine host stays menu-bar-only (.accessory); the separate Control Center process owns the Dock icon while open.
            if NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
            return
        }
        let hideWhenClosed = Self.appState?.hideDockIconWhenClosed ?? true
        let policy: NSApplication.ActivationPolicy = hideWhenClosed && !mainWindowOpen ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }
}

@main
public struct KabeApp: App {
    @NSApplicationDelegateAdaptor(KabeAppDelegate.self) private var appDelegate
    @State private var state: KabeAppState

    public init() {
        let isUI = KabeAppDelegate.isControlCenterProcess
        let configStore = try? KabeConfigStore()
        let bridge: (any WallpaperRuntimeBridge)? = isUI ? IPCWallpaperRuntimeBridge() : nil
        let appState = KabeAppState(configStore: configStore, runtimeBridge: bridge, isControlCenterProcess: isUI)
        _state = State(initialValue: appState)
        KabeAppDelegate.attach(appState: appState)
    }

    public var body: some Scene {
        MenuBarExtra("Kabe", systemImage: "sparkles.tv", isInserted: .constant(!KabeAppDelegate.isControlCenterProcess)) {
            MenuBarPopoverView(state: state)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("壁纸") {
                Button(state.isPaused ? "恢复播放" : "暂停壁纸") {
                    state.togglePaused()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Button(state.isMuted ? "取消静音" : "静音") {
                    state.toggleMuted()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Button("下一张壁纸") {
                    state.applyNextWallpaper()
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
                .disabled(state.items.isEmpty)

                Button("随机壁纸") {
                    state.applyRandomWallpaper()
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(state.items.isEmpty)

                Divider()

                Button("扫描壁纸库") {
                    Task {
                        await state.scanLibrary()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("导入文件夹…") {
                    if let folder = openFolderPanel(title: "选择壁纸或创意工坊目录") {
                        Task {
                            await state.importFolder(url: folder)
                        }
                    }
                }
                .keyboardShortcut("o", modifiers: [.command])
            }
        }
    }
}

private struct ControlCenterRootView: View {
    @Bindable var state: KabeAppState
    @Namespace private var navNamespace

    private var showInspector: Bool {
        state.selectedSection == .library && state.isInspectorPresented && state.selectedItem != nil
    }

    var body: some View {
        ZStack(alignment: .top) {
            KabeAmbientBackground()

            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showInspector {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    InspectorView(state: state)
                        .padding(.top, 68)
                        .padding(.trailing, 12)
                        .padding(.bottom, 12)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            floatingTopBar
                .padding(.top, 10)
                .padding(.leading, 78)
                .padding(.trailing, 16)
                .ignoresSafeArea(.container, edges: .top)

            if let error = state.errorMessage {
                VStack {
                    Spacer()
                    errorToast(error)
                        .padding(.bottom, 16)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let sheet = state.activeSheet {
                modalOverlay(for: sheet)
                    .transition(.opacity)
                    .zIndex(100)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: showInspector)
        .animation(.spring(response: 0.24, dampingFraction: 0.9), value: state.activeSheet)
        .onAppear {
            state.setMainWindowVisible(true)
        }
        .onDisappear {
            state.setMainWindowVisible(false)
        }
    }

    @ViewBuilder
    private func modalOverlay(for sheet: KabeActiveSheet) -> some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture {
                    state.activeSheet = nil
                }

            Group {
                switch sheet {
                case .steamCMD:
                    SteamCMDAssistantSheet(state: state) {
                        state.activeSheet = nil
                    }
                case .steamAccount:
                    SteamAccountSetupSheet(state: state, store: state.workshopStore) {
                        state.activeSheet = nil
                    }
                }
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.32), radius: 28, y: 12)
            .padding(24)
        }
    }

    private var floatingTopBar: some View {
        KabeGlassContainer(spacing: 12) {
            HStack(spacing: 12) {
                sectionSwitcher

                Spacer(minLength: 8)

                if state.selectedSection == .library || state.selectedSection == .workshop {
                    compactSearchField
                        .frame(maxWidth: 280)
                    Spacer(minLength: 8)
                }

                actionBar
            }
            .frame(height: 40)
        }
    }

    private var sectionSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(SidebarSection.allCases) { section in
                let isSelected = state.selectedSection == section
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        state.selectedSection = section
                    }
                } label: {
                    Text(section.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(.primary.opacity(0.11))
                                    .matchedGeometryEffect(id: "navSelection", in: navNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .kabeGlass(in: Capsule(), interactive: true)
    }

    private var compactSearchField: some View {
        let isWorkshop = state.selectedSection == .workshop
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            if isWorkshop {
                TextField("搜索创意工坊（回车）", text: Bindable(state.workshopStore).draftSearchText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .onSubmit {
                        state.workshopStore.submitSearch()
                    }

                if !state.workshopStore.draftSearchText.isEmpty || !state.workshopStore.submittedSearchText.isEmpty {
                    Button {
                        state.workshopStore.clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                TextField("搜索壁纸", text: $state.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.subheadline)

                if !state.searchQuery.isEmpty {
                    Button {
                        state.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .kabeGlass(in: Capsule(), interactive: true)
    }

    private var actionBar: some View {
        HStack(spacing: 2) {
            topIconButton(
                systemImage: state.isPaused ? "play.fill" : "pause.fill",
                help: state.isPaused ? "恢复播放" : "暂停壁纸",
                isActive: state.isPaused
            ) {
                state.togglePaused()
            }

            topIconButton(
                systemImage: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                help: state.isMuted ? "取消静音" : "静音",
                isActive: state.isMuted
            ) {
                state.toggleMuted()
            }

            Menu {
                Button {
                    if let folder = openFolderPanel(title: "选择壁纸或创意工坊目录") {
                        Task {
                            await state.importFolder(url: folder)
                        }
                    }
                } label: {
                    Label("导入文件夹…", systemImage: "folder.badge.plus")
                }

                Button {
                    state.showingSteamCMDSheet = true
                } label: {
                    Label("SteamCMD…", systemImage: "terminal")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 28)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("导入壁纸")

            topIconButton(
                systemImage: "arrow.clockwise",
                help: state.selectedSection == .workshop ? "刷新创意工坊" : "扫描壁纸库",
                isDisabled: state.selectedSection == .workshop ? state.workshopStore.isLoading : state.isScanning
            ) {
                if state.selectedSection == .workshop {
                    state.workshopStore.loadPage(state.workshopStore.currentPage)
                } else {
                    Task {
                        await state.scanLibrary()
                    }
                }
            }

            if state.selectedSection == .library {
                topIconButton(
                    systemImage: "sidebar.right",
                    help: "属性",
                    isActive: state.isInspectorPresented && state.selectedItem != nil
                ) {
                    if state.selectedItem == nil, let first = state.filteredItems.first ?? state.items.first {
                        state.selectItem(first, openInspector: true)
                    } else {
                        state.isInspectorPresented.toggle()
                    }
                }
            }
        }
        .padding(4)
        .kabeGlass(in: Capsule(), interactive: true)
    }

    private func topIconButton(
        systemImage: String,
        help: String,
        isActive: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                .frame(width: 30, height: 28)
                .background {
                    if isActive {
                        Circle().fill(Color.accentColor.opacity(0.14))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .help(help)
    }

    private func errorToast(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .lineLimit(1)
            Button {
                state.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .kabeGlass(in: Capsule(), interactive: true)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch state.selectedSection {
        case .library:
            LibraryView(state: state)
        case .workshop:
            SteamWorkshopView(state: state, store: state.workshopStore)
        case .displays:
            DisplaySettingsView(state: state)
        case .performance:
            PerformanceSettingsView(state: state)
        }
    }
}

private struct MenuBarPopoverView: View {
    @Bindable var state: KabeAppState

    private var activeItem: WorkshopItem? {
        if let primary = state.primaryDisplay,
           let ref = state.activeWallpapersByDisplay[primary.id],
           let item = state.item(for: ref) {
            return item
        }
        if let firstRef = state.activeWallpapersByDisplay.values.first {
            return state.item(for: firstRef)
        }
        return nil
    }

    var body: some View {
        KabeGlassContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 12) {
                currentWallpaperHeader

                HStack(spacing: 8) {
                    Button {
                        state.togglePaused()
                    } label: {
                        Label(state.isPaused ? "恢复" : "暂停", systemImage: state.isPaused ? "play.fill" : "pause.fill")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .kabeGlass(in: Capsule(), interactive: true)

                    Button {
                        state.toggleMuted()
                    } label: {
                        Label(state.isMuted ? "取消静音" : "静音", systemImage: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .kabeGlass(in: Capsule(), interactive: true)
                }

                HStack(spacing: 8) {
                    Button {
                        state.applyNextWallpaper()
                    } label: {
                        Label("下一张", systemImage: "forward.fill")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .kabeGlass(in: Capsule(), interactive: true)
                    .disabled(state.playlistCandidateCount == 0)
                    .opacity(state.playlistCandidateCount == 0 ? 0.45 : 1)

                    Button {
                        state.applyRandomWallpaper()
                    } label: {
                        Label("随机", systemImage: "shuffle")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .kabeGlass(in: Capsule(), interactive: true)
                    .disabled(state.playlistCandidateCount == 0)
                    .opacity(state.playlistCandidateCount == 0 ? 0.45 : 1)
                }

                HStack(spacing: 8) {
                    menuMetricPill(title: "FPS", value: state.metrics.fps > 0 ? String(format: "%.0f", state.metrics.fps) : "0")
                    menuMetricPill(title: "CPU", value: String(format: "%.1f%%", state.metrics.cpuUsagePercent))
                    menuMetricPill(title: "内存", value: String(format: "%.0f MB", state.metrics.memoryMB))
                }

                if !state.recentItems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(state.recentItems.prefix(4), id: \.id) { item in
                            let isActive = !state.assignedDisplays(for: item).isEmpty
                            Button {
                                state.applyWallpaper(item, toDisplay: nil)
                            } label: {
                                HStack(spacing: 8) {
                                    PreviewThumbnailView(url: item.previewURL, type: item.project.type, maxPixelSize: 120)
                                        .frame(width: 38, height: 24)
                                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                                    Text(state.displayTitle(for: item))
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)

                                    Spacer()

                                    if isActive {
                                        Circle()
                                            .fill(.green)
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()

                HStack {
                    Button {
                        KabeAppDelegate.presentMainWindow()
                    } label: {
                        Label("打开主窗口", systemImage: "macwindow")
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button("退出") {
                        NSApp.terminate(nil)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .font(.subheadline)
            }
            .padding(14)
            .frame(width: 296)
        }
        .onAppear {
            state.setMenuBarPopoverVisible(true)
        }
        .onDisappear {
            state.setMenuBarPopoverVisible(false)
        }
    }

    @ViewBuilder
    private var currentWallpaperHeader: some View {
        if let activeItem {
            ZStack(alignment: .bottomLeading) {
                PreviewThumbnailView(url: activeItem.previewURL, type: activeItem.project.type, maxPixelSize: 480)
                    .frame(height: 112)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                LinearGradient(
                    colors: [.clear, .black.opacity(0.68)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 6) {
                    Circle()
                        .fill(state.metrics.activePlaybackState.tintColor)
                        .frame(width: 6, height: 6)
                    Text(state.displayTitle(for: activeItem))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(10)
            }
        } else {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.tv")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                Text("Kabe")
                    .font(.headline)
                Spacer()
                PlaybackStatusPill(state: state.metrics.activePlaybackState)
            }
            .padding(10)
            .kabeGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func menuMetricPill(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .kabeGlass(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
