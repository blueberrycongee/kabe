import AppKit
import KabeCore
import SwiftUI

public struct DisplaySettingsView: View {
    @Bindable var state: KabeAppState

    private var selectedDisplay: DisplayScreenInfo? {
        if let id = state.selectedDisplayID, let match = state.displays.first(where: { $0.id == id }) {
            return match
        }
        return state.primaryDisplay
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerRow
                displayArrangementCanvas
                modeSection
                if let display = selectedDisplay {
                    selectedDisplayAssignmentSection(for: display)
                }
            }
            .padding(22)
        }
        .background(.background)
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Display Layout")
                    .font(.title2.weight(.semibold))
                Text("\(state.displays.count) connected display\(state.displays.count == 1 ? "" : "s") detected via AppKit")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    state.refreshScreens()
                } label: {
                    Label("Refresh Displays", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    state.clearAllWallpapers()
                } label: {
                    Label("Clear All", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .disabled(state.activeWallpapersByDisplay.isEmpty)
            }
        }
    }

    private var displayArrangementCanvas: some View {
        GeometryReader { geometry in
            let layout = computeDisplayRects(in: geometry.size.width - 40, height: geometry.size.height - 40)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.background.secondary)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.quaternary, lineWidth: 1)
                    )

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
                                    PreviewThumbnailView(url: assignedItem.previewURL, type: assignedItem.project.type, maxPixelSize: 400)
                                } else {
                                    LinearGradient(
                                        colors: [Color.secondary.opacity(0.18), Color.secondary.opacity(0.08)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                }

                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.65)],
                                    startPoint: .center,
                                    endPoint: .bottom
                                )

                                VStack(spacing: 0) {
                                    if display.isPrimary {
                                        HStack {
                                            Spacer()
                                            Text("PRIMARY")
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.ultraThickMaterial, in: Capsule())
                                            Spacer()
                                        }
                                        .padding(.top, 6)
                                    }
                                    Spacer()
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(display.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(display.resolutionLabel)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.8))
                                    if let assignedItem {
                                        Text(state.displayTitle(for: assignedItem))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.green)
                                            .lineLimit(1)
                                    } else {
                                        Text("No Wallpaper")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.65))
                                    }
                                }
                                .padding(9)
                            }
                            .frame(width: rect.width, height: rect.height)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor : Color.white.opacity(0.35),
                                        lineWidth: isSelected ? 3 : 1
                                    )
                            )
                            .shadow(color: .black.opacity(isSelected ? 0.22 : 0.10), radius: isSelected ? 8 : 3, y: 2)
                        }
                        .buttonStyle(.plain)
                        .offset(x: rect.minX + 20, y: rect.minY + 20)
                    }
                }
            }
        }
        .frame(height: 260)
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Multi-Display Mode")
                .font(.headline)

            HStack(spacing: 12) {
                ForEach(WallpaperDisplayMode.allCases) { mode in
                    let isSelected = state.displayMode == mode
                    Button {
                        state.displayMode = mode
                        if mode != .independent,
                           let primary = state.primaryDisplay,
                           let primaryRef = state.activeWallpapersByDisplay[primary.id],
                           let item = state.item(for: primaryRef) {
                            state.applyWallpaper(item, toDisplay: nil)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(mode.title)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(mode.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: isSelected ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func selectedDisplayAssignmentSection(for display: DisplayScreenInfo) -> some View {
        let currentRef = state.activeWallpapersByDisplay[display.id]
        let currentItem = state.item(for: currentRef)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(display.isPrimary ? "\(display.name) (Primary)" : display.name)
                        .font(.headline)
                    Text("Display ID \(display.id) • \(display.resolutionLabel)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if currentRef != nil {
                    Button("Clear This Display") {
                        state.clearWallpaper(onDisplay: display.id)
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let currentItem {
                HStack(spacing: 12) {
                    PreviewThumbnailView(url: currentItem.previewURL, type: currentItem.project.type, maxPixelSize: 280)
                        .frame(width: 112, height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.displayTitle(for: currentItem))
                            .font(.subheadline.weight(.semibold))
                        HStack(spacing: 6) {
                            WallpaperTypeBadge(type: currentItem.project.type, compact: true)
                            Text("#\(currentItem.id)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Inspect") {
                        state.selectedSection = .library
                        state.selectItem(currentItem, openInspector: true)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(12)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Text("Assign Wallpaper to \(display.name)")
                .font(.subheadline.weight(.semibold))
                .padding(.top, 4)

            if state.items.isEmpty {
                Text("Scan or import wallpapers in the Library tab to assign them to this display.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 230), spacing: 12)], spacing: 12) {
                    ForEach(state.items, id: \.id) { item in
                        let isAssignedHere = currentRef?.wallpaperID == item.id
                        Button {
                            state.applyWallpaper(item, toDisplay: display.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                PreviewThumbnailView(url: item.previewURL, type: item.project.type, maxPixelSize: 320)
                                    .frame(height: 96)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                HStack(spacing: 4) {
                                    Text(state.displayTitle(for: item))
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if isAssignedHere {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                            .font(.caption)
                                    }
                                }
                            }
                            .padding(8)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isAssignedHere ? Color.accentColor : Color.secondary.opacity(0.14), lineWidth: isAssignedHere ? 1.5 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func computeDisplayRects(in canvasWidth: CGFloat, height canvasHeight: CGFloat) -> [String: CGRect] {
        guard !state.displays.isEmpty, canvasWidth > 40, canvasHeight > 40 else { return [:] }
        var union = state.displays[0].frame
        for d in state.displays.dropFirst() {
            union = union.union(d.frame)
        }
        guard union.width > 0, union.height > 0 else { return [:] }

        let scale = min(canvasWidth / union.width, canvasHeight / union.height) * 0.92
        let scaledW = union.width * scale
        let scaledH = union.height * scale
        let offsetX = (canvasWidth - scaledW) * 0.5
        let offsetY = (canvasHeight - scaledH) * 0.5

        var result: [String: CGRect] = [:]
        for display in state.displays {
            let w = max(60, display.frame.width * scale)
            let h = max(44, display.frame.height * scale)
            let x = offsetX + (display.frame.minX - union.minX) * scale
            let y = offsetY + (union.maxY - display.frame.maxY) * scale
            result[display.id] = CGRect(x: x, y: y, width: w, height: h)
        }
        return result
    }
}
