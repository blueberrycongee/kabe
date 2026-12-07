import AppKit
import KabeCore
import SwiftUI

@main
public struct KabeApp: App {
    @State private var state = KabeAppState()

    public init() {}

    public var body: some Scene {
        WindowGroup("Kabe", id: "main") {
            ControlCenterRootView(state: state)
                .frame(minWidth: 980, minHeight: 640)
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Wallpaper") {
                Button(state.isPaused ? "Resume Wallpapers" : "Pause Wallpapers") {
                    state.togglePaused()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Button(state.isMuted ? "Unmute Audio" : "Mute Audio") {
                    state.toggleMuted()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Button("Scan Workshop Library") {
                    Task {
                        await state.scanLibrary()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("Import Wallpaper Folder…") {
                    if let folder = openFolderPanel(title: "Import Wallpaper or Workshop Folder") {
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
    @Bindable var state: KabeAppState

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 220)
                .frame(maxHeight: .infinity)
                .background(.ultraThinMaterial)

            Divider()

            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showInspector {
                Divider()
                InspectorView(state: state)
                    .frame(width: 340)
                    .frame(maxHeight: .infinity)
                    .background(.background)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    state.togglePaused()
                } label: {
                    Label(state.isPaused ? "Resume" : "Pause", systemImage: state.isPaused ? "play.fill" : "pause.fill")
                }
                .help(state.isPaused ? "Resume wallpapers" : "Pause wallpapers")

                Button {
                    state.toggleMuted()
                } label: {
                    Label(state.isMuted ? "Unmute" : "Mute", systemImage: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .help(state.isMuted ? "Unmute audio" : "Mute audio")

                if state.selectedSection == .library {
                    Button {
                        if let folder = openFolderPanel(title: "Import Wallpaper or Workshop Folder") {
                            Task {
                                await state.importFolder(url: folder)
                            }
                        }
                    } label: {
                        Label("Import", systemImage: "folder.badge.plus")
                    }
                    .help("Import wallpaper folder")

                    Button {
                        state.showingSteamCMDSheet = true
                    } label: {
                        Label("SteamCMD", systemImage: "terminal")
                    }
                    .help("SteamCMD download assistant")

                    Button {
                        Task {
                            await state.scanLibrary()
                        }
                    } label: {
                        Label("Scan", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.isScanning)
                    .help("Rescan Workshop directories")

                    Button {
                        state.isInspectorPresented.toggle()
                    } label: {
                        Label("Inspector", systemImage: "sidebar.right")
                    }
                    .help("Toggle Inspector")
                }
            }
        }
        .searchable(
            text: $state.searchQuery,
            placement: .toolbar,
            prompt: "Search wallpapers, IDs, authors, or tags"
        )
    }

    private var showInspector: Bool {
        state.selectedSection == .library && state.isInspectorPresented && state.selectedItem != nil
    }

    private var sidebar: some View {
        List(selection: sidebarSelectionBinding) {
            Section("Workspace") {
                ForEach(SidebarSection.allCases) { section in
                    Label(section.title, systemImage: section.systemImage)
                        .tag(section)
                }
            }

            if !state.activeWallpapersByDisplay.isEmpty {
                Section("Active Displays") {
                    ForEach(state.displays) { display in
                        if let ref = state.activeWallpapersByDisplay[display.id] {
                            let item = state.item(for: ref)
                            HStack(spacing: 8) {
                                Image(systemName: "display")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(display.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(item.map { state.displayTitle(for: $0) } ?? "#\(ref.wallpaperID)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                state.selectedSection = .displays
                                state.selectedDisplayID = display.id
                            }
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                HStack(spacing: 8) {
                    PlaybackStatusPill(state: state.metrics.activePlaybackState)
                    Spacer()
                    if state.metrics.fps > 0 {
                        Text("\(Int(state.metrics.fps)) FPS")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = state.errorMessage {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let status = state.statusMessage {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
    }

    private var sidebarSelectionBinding: Binding<SidebarSection?> {
        Binding(
            get: { state.selectedSection },
            set: { newValue in
                if let newValue {
                    state.selectedSection = newValue
                }
            }
        )
    }

    @ViewBuilder
    private var detailContent: some View {
        switch state.selectedSection {
        case .library:
            LibraryView(state: state)
                .navigationTitle("Workshop Library")
        case .displays:
            DisplaySettingsView(state: state)
                .navigationTitle("Displays")
        case .performance:
            PerformanceSettingsView(state: state)
                .navigationTitle("Engine & Power")
        }
    }
}

private struct MenuBarPopoverView: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var state: KabeAppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles.tv")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Kabe")
                            .font(.headline)
                        Text("\(state.displays.count) Display\(state.displays.count == 1 ? "" : "s")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                PlaybackStatusPill(state: state.metrics.activePlaybackState)
            }

            HStack(spacing: 8) {
                menuMetricPill(title: "FPS", value: state.metrics.fps > 0 ? String(format: "%.0f", state.metrics.fps) : "0")
                menuMetricPill(title: "CPU", value: String(format: "%.1f%%", state.metrics.cpuUsagePercent))
                menuMetricPill(title: "MEM", value: String(format: "%.0f MB", state.metrics.memoryMB))
            }

            HStack(spacing: 8) {
                Button {
                    state.togglePaused()
                } label: {
                    Label(state.isPaused ? "Resume" : "Pause", systemImage: state.isPaused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    state.toggleMuted()
                } label: {
                    Label(state.isMuted ? "Unmute" : "Mute", systemImage: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if !state.recentItems.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recent Wallpapers")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(state.recentItems.prefix(4), id: \.id) { item in
                        let isActive = !state.assignedDisplays(for: item).isEmpty
                        Button {
                            state.applyWallpaper(item, toDisplay: nil)
                        } label: {
                            HStack(spacing: 8) {
                                PreviewThumbnailView(url: item.previewURL, type: item.project.type, maxPixelSize: 120)
                                    .frame(width: 34, height: 22)
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                Text(state.displayTitle(for: item))
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                if isActive {
                                    Circle()
                                        .fill(.green)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 2)
                    }
                }
            }

            Divider()

            HStack {
                Button {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Open Control Center", systemImage: "macwindow")
                }
                .buttonStyle(.borderless)

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
            .font(.subheadline)
        }
        .padding(14)
        .frame(width: 310)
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
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
