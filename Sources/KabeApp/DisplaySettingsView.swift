import AppKit
import KabeCore
import SwiftUI

private extension WallpaperDisplayMode {
    var localizedLabel: String {
        switch self {
        case .independent: return "独立"
        case .mirror: return "镜像"
        case .span: return "扩展"
        }
    }
}

public struct DisplaySettingsView: View {
    @Bindable var state: KabeAppState

    private var selectedDisplay: DisplayScreenInfo? {
        if let id = state.selectedDisplayID, let match = state.displays.first(where: { $0.id == id }) {
            return match
        }
        return state.primaryDisplay
    }

    public init(state: KabeAppState) {
        self.state = state
    }

    public var body: some View {
        KabeScrollView(topInset: 64, bottomInset: 16) {
            VStack(alignment: .leading, spacing: 18) {
                headerControls
                displayArrangementCanvas
                displayCardsGrid
            }
            .padding(.top, 70)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerControls: some View {
        HStack(spacing: 12) {
            Picker("布局模式", selection: displayModeBinding) {
                ForEach(WallpaperDisplayMode.allCases) { mode in
                    Text(mode.localizedLabel).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 210)

            Spacer()

            Button {
                state.refreshScreens()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)

            Button(role: .destructive) {
                state.clearAllWallpapers()
            } label: {
                Label("全部清除", systemImage: "xmark.circle")
            }
            .buttonStyle(.bordered)
            .disabled(state.activeWallpapersByDisplay.isEmpty)
        }
    }

    private var displayModeBinding: Binding<WallpaperDisplayMode> {
        Binding(
            get: { state.displayMode },
            set: { mode in
                state.displayMode = mode
                if mode != .independent,
                   let primary = state.primaryDisplay,
                   let primaryRef = state.activeWallpapersByDisplay[primary.id],
                   let item = state.item(for: primaryRef) {
                    state.applyWallpaper(item, toDisplay: nil)
                }
            }
        )
    }

    private var displayArrangementCanvas: some View {
        GeometryReader { geometry in
            let layout = computeDisplayRects(in: geometry.size.width - 36, height: geometry.size.height - 36)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.quaternary.opacity(0.28))

                ForEach(state.displays) { display in
                    if let rect = layout[display.id] {
                        let ref = state.activeWallpapersByDisplay[display.id]
                        let assignedItem = state.item(for: ref)
                        let isSelected = selectedDisplay?.id == display.id

                        Button {
                            state.selectedDisplayID = display.id
                        } label: {
                            ZStack(alignment: .bottomLeading) {
                                if let assignedItem {
                                    PreviewThumbnailView(url: assignedItem.previewURL, type: assignedItem.project.type, maxPixelSize: 420)
                                } else {
                                    LinearGradient(
                                        colors: [Color.secondary.opacity(0.18), Color.secondary.opacity(0.08)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                }

                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.68)],
                                    startPoint: .center,
                                    endPoint: .bottom
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(display.name)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        if display.isPrimary {
                                            Text("主屏")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(.white.opacity(0.22), in: Capsule())
                                        }
                                    }

                                    Text(display.resolutionLabel)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                                .padding(9)
                            }
                            .frame(width: rect.width, height: rect.height)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor : Color.white.opacity(0.32),
                                        lineWidth: isSelected ? 2.5 : 1
                                    )
                            )
                            .shadow(color: .black.opacity(isSelected ? 0.22 : 0.10), radius: isSelected ? 8 : 3, y: 2)
                        }
                        .buttonStyle(.plain)
                        .offset(x: rect.minX + 18, y: rect.minY + 18)
                    }
                }
            }
        }
        .frame(height: 220)
        .kabeGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var displayCardsGrid: some View {
        KabeGlassContainer(spacing: 14) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320, maximum: 480), spacing: 14)], spacing: 14) {
                ForEach(state.displays) { display in
                    displayCard(for: display)
                }
            }
        }
    }

    private func displayCard(for display: DisplayScreenInfo) -> some View {
        let currentRef = state.activeWallpapersByDisplay[display.id]
        let currentItem = state.item(for: currentRef)
        let isSelected = selectedDisplay?.id == display.id

        return HStack(spacing: 14) {
            Group {
                if let currentItem {
                    PreviewThumbnailView(url: currentItem.previewURL, type: currentItem.project.type, maxPixelSize: 280)
                } else {
                    ZStack {
                        Color.secondary.opacity(0.12)
                        Image(systemName: "display")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 112, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(display.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    if display.isPrimary {
                        Text("主屏")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                }

                Text(display.resolutionLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(currentItem.map { state.displayTitle(for: $0) } ?? "未设置")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(currentItem != nil ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 6) {
                Menu {
                    if state.items.isEmpty {
                        Text("壁纸库为空")
                    } else {
                        ForEach(state.items, id: \.id) { item in
                            Button {
                                state.selectedDisplayID = display.id
                                state.applyWallpaper(item, toDisplay: display.id)
                            } label: {
                                if currentRef?.wallpaperID == item.id {
                                    Label(state.displayTitle(for: item), systemImage: "checkmark")
                                } else {
                                    Text(state.displayTitle(for: item))
                                }
                            }
                        }
                    }
                } label: {
                    Label(currentItem == nil ? "选择壁纸" : "更换", systemImage: "photo")
                        .font(.caption.weight(.medium))
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()

                HStack(spacing: 6) {
                    if let currentItem {
                        Button {
                            state.selectedSection = .library
                            state.selectItem(currentItem, openInspector: true)
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("属性")
                    }

                    if currentRef != nil {
                        Button {
                            state.clearWallpaper(onDisplay: display.id)
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("清除")
                    }
                }
            }
        }
        .padding(14)
        .kabeGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: true)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.65) : .clear, lineWidth: 1.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            state.selectedDisplayID = display.id
        }
    }

    private func computeDisplayRects(in canvasWidth: CGFloat, height canvasHeight: CGFloat) -> [String: CGRect] {
        guard !state.displays.isEmpty, canvasWidth > 40, canvasHeight > 40 else { return [:] }
        var union = state.displays[0].frame
        for d in state.displays.dropFirst() {
            union = union.union(d.frame)
        }
        guard union.width > 0, union.height > 0 else { return [:] }

        let scale = min(canvasWidth / union.width, canvasHeight / union.height) * 0.90
        let scaledW = union.width * scale
        let scaledH = union.height * scale
        let offsetX = (canvasWidth - scaledW) * 0.5
        let offsetY = (canvasHeight - scaledH) * 0.5

        var result: [String: CGRect] = [:]
        for display in state.displays {
            let w = max(64, display.frame.width * scale)
            let h = max(44, display.frame.height * scale)
            let x = offsetX + (display.frame.minX - union.minX) * scale
            let y = offsetY + (union.maxY - display.frame.maxY) * scale
            result[display.id] = CGRect(x: x, y: y, width: w, height: h)
        }
        return result
    }
}
