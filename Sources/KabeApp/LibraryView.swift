import AppKit
import KabeCore
import SwiftUI
import UniformTypeIdentifiers

public struct LibraryView: View {
    @Bindable var state: KabeAppState
    @State private var isDropTargeted = false

    private let columns = [
        GridItem(.adaptive(minimum: 224, maximum: 280), spacing: 16, alignment: .top),
    ]

    public var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()
            contentBody
        }
        .background(.background)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
        .overlay {
            if isDropTargeted {
                dropOverlay
            }
        }
        .sheet(isPresented: $state.showingSteamCMDSheet) {
            SteamCMDAssistantSheet(state: state)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("Type", selection: $state.typeFilter) {
                ForEach(WallpaperTypeFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 300)

            if !state.availableTags.isEmpty {
                Menu {
                    Button {
                        state.selectedTag = nil
                    } label: {
                        if state.selectedTag == nil {
                            Label("All Tags", systemImage: "checkmark")
                        } else {
                            Text("All Tags")
                        }
                    }
                    Divider()
                    ForEach(state.availableTags, id: \.self) { tag in
                        Button {
                            state.selectedTag = tag
                        } label: {
                            if state.selectedTag == tag {
                                Label(tag, systemImage: "checkmark")
                            } else {
                                Text(tag)
                            }
                        }
                    }
                } label: {
                    Label(state.selectedTag ?? "All Tags", systemImage: "tag")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Spacer()

            Text("\(state.filteredItems.count) of \(state.items.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Menu {
                ForEach(LibrarySortOrder.allCases) { order in
                    Button {
                        state.sortOrder = order
                    } label: {
                        if state.sortOrder == order {
                            Label(order.title, systemImage: "checkmark")
                        } else {
                            Text(order.title)
                        }
                    }
                }
            } label: {
                Label("Sort: \(state.sortOrder.title)", systemImage: "arrow.up.arrow.down")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private var contentBody: some View {
        if state.items.isEmpty && !state.isScanning {
            emptyLibraryState
        } else if state.filteredItems.isEmpty && !state.isScanning {
            ContentUnavailableView {
                Label("No Matching Wallpapers", systemImage: "magnifyingglass")
            } description: {
                Text("Try clearing your search query or adjusting the type and tag filters.")
            } actions: {
                Button("Reset Filters") {
                    state.searchQuery = ""
                    state.typeFilter = .all
                    state.selectedTag = nil
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(state.filteredItems, id: \.id) { item in
                        WallpaperCardView(
                            item: item,
                            title: state.displayTitle(for: item),
                            isSelected: state.selectedItemID == item.id,
                            assignedDisplays: state.assignedDisplays(for: item),
                            allDisplays: state.displays,
                            onSelect: {
                                state.selectItem(item, openInspector: true)
                            },
                            onApply: { displayID in
                                state.selectItem(item, openInspector: true)
                                state.applyWallpaper(item, toDisplay: displayID)
                            },
                            onReveal: {
                                NSWorkspace.shared.activateFileViewerSelecting([item.directoryURL])
                            }
                        )
                    }
                }
                .padding(18)
            }
        }
    }

    private var emptyLibraryState: some View {
        VStack(spacing: 22) {
            Spacer()

            VStack(spacing: 14) {
                Image(systemName: "photo.stack.fill")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(.secondary)

                Text("No Wallpapers Found")
                    .font(.title2.weight(.semibold))

                Text("Drop a Wallpaper Engine folder here, import a local directory, scan your Steam Workshop library, or generate a SteamCMD download command.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            HStack(spacing: 12) {
                Button {
                    if let folder = openFolderPanel(title: "Import Wallpaper or Workshop Folder") {
                        Task {
                            await state.importFolder(url: folder)
                        }
                    }
                } label: {
                    Label("Import Folder…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    Task {
                        await state.scanLibrary()
                    }
                } label: {
                    Label("Scan Steam Library", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)

                Button {
                    state.showingSteamCMDSheet = true
                } label: {
                    Label("SteamCMD Assistant", systemImage: "terminal")
                }
                .buttonStyle(.bordered)
            }

            VStack(spacing: 4) {
                Text("Default Steam Workshop Path")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("~/Library/Application Support/Steam/steamapps/workshop/content/431960")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
                .foregroundStyle(.quaternary)
                .padding(28)
        )
    }

    private var dropOverlay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .padding(12)
            VStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(Color.accentColor)
                Text("Drop Wallpaper Folder to Import")
                    .font(.headline)
                Text("Folders containing project.json or Workshop collections are supported.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
            )
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else {
                    return
                }
                Task { @MainActor in
                    await state.importFolder(url: url)
                }
            }
        }
        return accepted
    }
}

private struct WallpaperCardView: View {
    let item: WorkshopItem
    let title: String
    let isSelected: Bool
    let assignedDisplays: [DisplayScreenInfo]
    let allDisplays: [DisplayScreenInfo]
    let onSelect: () -> Void
    let onApply: (String?) -> Void
    let onReveal: () -> Void

    @State private var isHovered = false

    private var isActive: Bool { !assignedDisplays.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                PreviewThumbnailView(url: item.previewURL, type: item.project.type)
                    .frame(height: 138)
                    .frame(maxWidth: .infinity)

                HStack {
                    WallpaperTypeBadge(type: item.project.type, compact: true)
                    Spacer()
                    if isActive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(.green)
                                .frame(width: 6, height: 6)
                            Text(assignedDisplays.count == 1 ? "Active" : "\(assignedDisplays.count) Displays")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.ultraThickMaterial, in: Capsule())
                    }
                }
                .padding(8)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                HStack(spacing: 6) {
                    Text("#\(item.id)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(formatBytes(item.sizeBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor : (isHovered ? Color.secondary.opacity(0.35) : Color.secondary.opacity(0.14)),
                    lineWidth: isSelected ? 2 : 1
                )
        )
        .shadow(color: .black.opacity(isHovered ? 0.14 : 0.05), radius: isHovered ? 8 : 3, y: isHovered ? 3 : 1)
        .scaleEffect(isHovered ? 1.01 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(count: 2) {
            onApply(nil)
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
        .contextMenu {
            Button {
                onApply(nil)
            } label: {
                Label("Apply to Primary Display", systemImage: "play.fill")
            }

            if allDisplays.count > 1 {
                Menu("Apply to Display") {
                    ForEach(allDisplays) { display in
                        Button(display.name) {
                            onApply(display.id)
                        }
                    }
                }
            }

            Divider()

            Button {
                onSelect()
            } label: {
                Label("Inspect & Customize", systemImage: "slider.horizontal.3")
            }

            Button {
                onReveal()
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
        }
    }
}
