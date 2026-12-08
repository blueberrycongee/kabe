import AppKit
import KabeCore
import SwiftUI

extension Notification.Name {
    static let kabeOpenMainWindowRequested = Notification.Name("KabeOpenMainWindowRequested")
}

@MainActor
public final class KabeAppDelegate: NSObject, NSApplicationDelegate {
    private static weak var appState: KabeAppState?

    private weak var mainWindow: NSWindow?
    private var openMainWindowAction: (() -> Void)?
    private var mainWindowOpen = true
    private var mainWindowVisible = true
    private var didInstallWindowObservers = false

    public override init() {
        super.init()
    }

    static func attach(appState: KabeAppState) {
        self.appState = appState
    }

    static func registerOpenMainWindow(_ action: @escaping @MainActor () -> Void) {
        guard let delegate = NSApp.delegate as? KabeAppDelegate else { return }
        delegate.openMainWindowAction = action
    }

    static func refreshActivationPolicy() {
        guard let delegate = NSApp.delegate as? KabeAppDelegate else { return }
        delegate.updateActivationPolicy()
    }

    static func activateForMainWindowPresentation() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
    }

    static func presentMainWindow(openAction: (@MainActor () -> Void)? = nil) {
        guard let delegate = NSApp.delegate as? KabeAppDelegate else {
            activateForMainWindowPresentation()
            openAction?()
            return
        }
        if let openAction {
            delegate.openMainWindowAction = openAction
        }
        delegate.presentMainWindowInternal()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        installWindowObservers()
        captureExistingMainWindow()
        updateActivationPolicy()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Desktop wallpaper windows are always visible NSWindows, so `hasVisibleWindows`
        // is true even when the control-center window is closed. Always surface the main window.
        presentMainWindowInternal()
        return false
    }

    private func presentMainWindowInternal() {
        mainWindowOpen = true
        Self.activateForMainWindowPresentation()

        // Dismiss the MenuBarExtra popover if it is currently key so macOS doesn't swallow focus.
        if let keyWindow = NSApp.keyWindow, !isMainWindowCandidate(keyWindow),
           keyWindow.level != NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow))) {
            keyWindow.orderOut(nil)
        }

        if let existing = resolveMainWindow(), existing.isVisible || existing.isMiniaturized {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            markMainWindowVisible(true, window: existing)
            return
        }

        // Open via SwiftUI's OpenWindowAction after switching activationPolicy to .regular.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            Self.activateForMainWindowPresentation()
            if let openAction = self.openMainWindowAction {
                openAction()
            } else {
                NotificationCenter.default.post(name: .kabeOpenMainWindowRequested, object: nil)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Self.activateForMainWindowPresentation()
                if let win = self.resolveMainWindow() {
                    if win.isMiniaturized { win.deminiaturize(nil) }
                    win.makeKeyAndOrderFront(nil)
                    win.orderFrontRegardless()
                    self.markMainWindowVisible(true, window: win)
                }
            }
        }
    }

    private func resolveMainWindow() -> NSWindow? {
        if let mainWindow, NSApp.windows.contains(where: { $0 === mainWindow }) {
            return mainWindow
        }
        if let found = NSApp.windows.first(where: { isMainWindowCandidate($0) }) {
            mainWindow = found
            return found
        }
        return nil
    }

    private func installWindowObservers() {
        guard !didInstallWindowObservers else { return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleWindowDidBecomeKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidMiniaturize(_:)), name: NSWindow.didMiniaturizeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidDeminiaturize(_:)), name: NSWindow.didDeminiaturizeNotification, object: nil)
        didInstallWindowObservers = true
    }

    @objc private func handleWindowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isMainWindowCandidate(window) else { return }
        markMainWindowVisible(true, window: window)
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === mainWindow || isMainWindowCandidate(window) else { return }
        mainWindow = nil
        mainWindowOpen = false
        markMainWindowVisible(false)
    }

    @objc private func handleWindowDidMiniaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        markMainWindowVisible(false)
    }

    @objc private func handleWindowDidDeminiaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        markMainWindowVisible(true, window: window)
    }

    private func captureExistingMainWindow() {
        guard let window = NSApp.windows.first(where: { isMainWindowCandidate($0) }) else { return }
        captureMainWindow(window)
    }

    private func isMainWindowCandidate(_ window: NSWindow) -> Bool {
        guard !(window is NSPanel),
              window.parent == nil,
              window.styleMask.contains(.titled),
              !window.styleMask.contains(.utilityWindow),
              window.level == .normal else {
            return false
        }
        if let identifier = window.identifier?.rawValue.lowercased(), identifier.contains("main") {
            return true
        }
        return window.title == "Kabe"
    }

    private func captureMainWindow(_ window: NSWindow) {
        mainWindow = window
    }

    private func markMainWindowVisible(_ visible: Bool, window: NSWindow? = nil) {
        if let window {
            captureMainWindow(window)
        }
        if visible {
            mainWindowOpen = true
        }
        mainWindowVisible = visible
        Self.appState?.setMainWindowVisible(visible)
        updateActivationPolicy()
    }

    private func updateActivationPolicy() {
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
        let appState = KabeAppState()
        _state = State(initialValue: appState)
        KabeAppDelegate.attach(appState: appState)
    }

    public var body: some Scene {
        Window("Kabe", id: "main") {
            ControlCenterRootView(state: state)
                .frame(minWidth: 960, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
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

        MenuBarExtra("Kabe", systemImage: "sparkles.tv") {
            MenuBarPopoverView(state: state)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct ControlCenterRootView: View {
    @Environment(\.openWindow) private var openWindow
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
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: showInspector)
        .sheet(isPresented: $state.showingSteamCMDSheet) {
            SteamCMDAssistantSheet(state: state)
        }
        .onAppear {
            state.setMainWindowVisible(true)
            KabeAppDelegate.registerOpenMainWindow {
                openWindow(id: "main")
            }
        }
        .onDisappear {
            state.setMainWindowVisible(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .kabeOpenMainWindowRequested)) { _ in
            openWindow(id: "main")
            KabeAppDelegate.activateForMainWindowPresentation()
        }
    }

    private var floatingTopBar: some View {
        KabeGlassContainer(spacing: 12) {
            HStack(spacing: 12) {
                sectionSwitcher

                Spacer(minLength: 8)

                if state.selectedSection == .library {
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
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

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
                help: "扫描壁纸库",
                isDisabled: state.isScanning
            ) {
                Task {
                    await state.scanLibrary()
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
        case .displays:
            DisplaySettingsView(state: state)
        case .performance:
            PerformanceSettingsView(state: state)
        }
    }
}

private struct MenuBarPopoverView: View {
    @Environment(\.openWindow) private var openWindow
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
                        KabeAppDelegate.presentMainWindow {
                            openWindow(id: "main")
                        }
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
            KabeAppDelegate.registerOpenMainWindow {
                openWindow(id: "main")
            }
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
