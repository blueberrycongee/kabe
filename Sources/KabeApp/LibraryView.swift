import AppKit
import KabeCore
import SwiftUI
import UniformTypeIdentifiers

public struct LibraryView: View {
    @Bindable var state: KabeAppState
    @State private var isDropTargeted = false

    private let columns = [
        GridItem(.adaptive(minimum: 236, maximum: 300), spacing: 16, alignment: .top),
    ]

    private var hasTrailingInspector: Bool {
        state.isInspectorPresented && state.selectedItem != nil
    }

    public init(state: KabeAppState) {
        self.state = state
    }

    public var body: some View {
        Group {
            if state.items.isEmpty && !state.isScanning {
                emptyLibraryState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        filterBar

                        if state.filteredItems.isEmpty && !state.isScanning {
                            emptyFilteredState
                        } else {
                            LazyVGrid(columns: columns, spacing: 16) {
                                ForEach(state.filteredItems, id: \.id) { item in
                                    WallpaperCardView(
                                        item: item,
                                        title: state.displayTitle(for: item),
                                        isSelected: state.selectedItemID == item.id,
                                        isActive: !state.assignedDisplays(for: item).isEmpty,
                                        isFavorite: state.isFavorite(item),
                                        allDisplays: state.displays,
                                        onSelect: {
                                            state.selectItem(item, openInspector: true)
                                        },
                                        onApply: { displayID in
                                            state.selectItem(item, openInspector: true)
                                            state.applyWallpaper(item, toDisplay: displayID)
                                        },
                                        onToggleFavorite: {
                                            state.toggleFavorite(item)
                                        },
                                        onReveal: {
                                            NSWorkspace.shared.activateFileViewerSelecting([item.directoryURL])
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(.top, 68)
                    .padding(.leading, 20)
                    .padding(.trailing, hasTrailingInspector ? 334 : 20)
                    .padding(.bottom, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
        .overlay {
            if isDropTargeted {
                dropOverlay
            }
        }
    }

    private var filterBar: some View {
        KabeGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(WallpaperTypeFilter.allCases) { filter in
                    let isSelected = state.typeFilter == filter
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            state.typeFilter = filter
                        }
                    } label: {
                        Text(filter.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background {
                                if isSelected {
                                    Capsule().fill(Color.accentColor.opacity(0.18))
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .kabeGlass(in: Capsule(), interactive: true)
                }

                Spacer()

                Text("共 \(state.filteredItems.count) 项")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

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
                    Label(state.sortOrder.title, systemImage: "arrow.up.arrow.down")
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
        }
    }

    private var emptyLibraryState: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "photo.stack")
                .font(.system(size: 46, weight: .ultraLight))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    if let folder = openFolderPanel(title: "选择壁纸或创意工坊目录") {
                        Task {
                            await state.importFolder(url: folder)
                        }
                    }
                } label: {
                    Label("导入文件夹", systemImage: "folder.badge.plus")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    state.showingSteamCMDSheet = true
                } label: {
                    Label("SteamCMD", systemImage: "terminal")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }

            Spacer()
        }
        .padding(.top, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyFilteredState: some View {
        VStack(spacing: 14) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)

            Text("无匹配壁纸")
                .font(.headline)
                .foregroundStyle(.secondary)

            Button("重置筛选") {
                state.searchQuery = ""
                state.typeFilter = .all
                state.selectedTag = nil
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    private var dropOverlay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 2)
                .padding(14)

            Label("松开导入壁纸目录", systemImage: "tray.and.arrow.down")
                .font(.headline)
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .kabeGlass(in: Capsule())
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
    let isActive: Bool
    let isFavorite: Bool
    let allDisplays: [DisplayScreenInfo]
    let onSelect: () -> Void
    let onApply: (String?) -> Void
    let onToggleFavorite: () -> Void
    let onReveal: () -> Void

    @State private var isHovered = false
    @State private var isPulsing = false

    private let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .overlay {
                PreviewThumbnailView(url: item.previewURL, type: item.project.type)
            }
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.72)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 62)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 6) {
                    Image(systemName: item.project.type.symbolName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.86))

                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if isActive {
                        ZStack {
                            Circle()
                                .fill(.green.opacity(0.42))
                                .frame(width: 15, height: 15)
                                .scaleEffect(isPulsing ? 1.18 : 0.72)
                                .opacity(isPulsing ? 0.12 : 0.38)
                            Circle()
                                .fill(.green)
                                .frame(width: 7, height: 7)
                        }
                        .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: isPulsing)
                        .onAppear {
                            isPulsing = true
                        }
                    }
                }
                .padding(.horizontal, 11)
                .padding(.bottom, 9)
            }
            .overlay(alignment: .topLeading) {
                if isHovered {
                    Text(item.project.type.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.30), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                        .padding(10)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 6) {
                    if isHovered || isFavorite {
                        Button {
                            onToggleFavorite()
                        } label: {
                            Image(systemName: isFavorite ? "heart.fill" : "heart")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isFavorite ? Color.red : Color.primary)
                                .frame(width: 26, height: 24)
                        }
                        .buttonStyle(.plain)
                        .kabeGlass(in: Capsule(), interactive: true)
                        .help(isFavorite ? "取消收藏" : "收藏")
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    }

                    if isHovered || isSelected {
                        Button {
                            onApply(nil)
                        } label: {
                            Label("应用", systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        .kabeGlass(in: Capsule(), interactive: true)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    }
                }
                .padding(10)
            }
            .clipShape(cardShape)
            .overlay {
                cardShape.strokeBorder(
                    isActive ? Color.accentColor.opacity(0.95) : isSelected ? Color.accentColor : Color.white.opacity(isHovered ? 0.28 : 0.10),
                    lineWidth: isActive || isSelected ? 2 : 0.75
                )
            }
            .shadow(color: isActive ? Color.accentColor.opacity(0.24) : .clear, radius: 14, y: 0)
            .shadow(color: .black.opacity(isHovered ? 0.20 : 0.08), radius: isHovered ? 12 : 4, y: isHovered ? 6 : 2)
            .scaleEffect(isHovered ? 1.015 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .contentShape(cardShape)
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
                    Label("设为壁纸", systemImage: "play.fill")
                }

                Button {
                    onToggleFavorite()
                } label: {
                    Label(isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? "heart.fill" : "heart")
                }

                if allDisplays.count > 1 {
                    Menu("应用到显示器") {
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
                    Label("属性", systemImage: "slider.horizontal.3")
                }

                Button {
                    onReveal()
                } label: {
                    Label("在访达中显示", systemImage: "folder")
                }
            }
    }
}
