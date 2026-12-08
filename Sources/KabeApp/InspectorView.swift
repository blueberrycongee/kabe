import AppKit
import KabeCore
import SwiftUI

public struct InspectorView: View {
    @Bindable var state: KabeAppState
    @State private var copiedWorkshopID = false

    private let cardShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    public init(state: KabeAppState) {
        self.state = state
    }

    public var body: some View {
        Group {
            if let item = state.selectedItem {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerSection(for: item)
                        actionRow(for: item)
                        propertiesSection
                    }
                    .padding(14)
                }
            }
        }
        .frame(width: 310)
        .frame(maxHeight: .infinity, alignment: .top)
        .kabeGlass(in: cardShape)
        .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
        .onChange(of: state.selectedItemID) { _, _ in
            copiedWorkshopID = false
        }
    }

    private func headerSection(for item: WorkshopItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear
                .aspectRatio(16.0 / 10.0, contentMode: .fit)
                .overlay {
                    PreviewThumbnailView(url: item.previewURL, type: item.project.type, maxPixelSize: 640)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    Button {
                        state.isInspectorPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.primary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .kabeGlass(in: Circle(), interactive: true)
                    .padding(8)
                    .help("关闭")
                }

            Text(state.displayTitle(for: item))
                .font(.headline)
                .lineLimit(2)
                .textSelection(.enabled)

            metadataRow(for: item)
        }
    }

    private func metadataRow(for item: WorkshopItem) -> some View {
        HStack(spacing: 6) {
            metadataChip(
                icon: item.project.type.symbolName,
                text: item.project.type.displayName,
                tint: item.project.type.accentColor
            )

            metadataChip(
                icon: "internaldrive",
                text: ByteCountFormatter.string(fromByteCount: Int64(item.sizeBytes), countStyle: .file),
                tint: .secondary
            )

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.id, forType: .string)
                copiedWorkshopID = true
                Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    copiedWorkshopID = false
                }
            } label: {
                metadataChip(
                    icon: copiedWorkshopID ? "checkmark" : "number",
                    text: item.id,
                    tint: copiedWorkshopID ? .green : .secondary
                )
            }
            .buttonStyle(.plain)
            .help("复制工坊 ID")

            Spacer(minLength: 0)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.directoryURL])
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .kabeGlass(in: Circle(), interactive: true)
            .help("在访达中显示")
        }
    }

    private func metadataChip(icon: String, text: String, tint: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(tint.opacity(0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.16), lineWidth: 0.5))
    }

    private func actionRow(for item: WorkshopItem) -> some View {
        HStack(spacing: 8) {
            Button {
                state.applyWallpaper(item, toDisplay: nil)
            } label: {
                Text("设为壁纸")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            Button {
                state.toggleFavorite(item)
            } label: {
                Image(systemName: state.isFavorite(item) ? "heart.fill" : "heart")
                    .foregroundStyle(state.isFavorite(item) ? Color.red : Color.secondary)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help(state.isFavorite(item) ? "取消收藏" : "收藏")

            if state.displays.count > 1 {
                Menu {
                    ForEach(state.displays) { display in
                        Button(display.name) {
                            state.applyWallpaper(item, toDisplay: display.id)
                        }
                    }
                    Divider()
                    Button("全部显示器") {
                        for display in state.displays {
                            state.applyWallpaper(item, toDisplay: display.id)
                        }
                    }
                } label: {
                    Image(systemName: "display.2")
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .help("应用到显示器")
            }

            if let propertySet = state.currentPropertySet, !propertySet.definitions.isEmpty {
                Button {
                    state.resetSelectedProperties()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .disabled(propertySet.overrides.isEmpty)
                .help("重置属性")
            }
        }
    }

    @ViewBuilder
    private var propertiesSection: some View {
        if let propertySet = state.currentPropertySet {
            let entries = filteredPropertyEntries(from: propertySet)
            if !entries.isEmpty {
                Divider()
                    .opacity(0.5)

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(entries) { entry in
                        DynamicPropertyRow(
                            property: entry.definition,
                            label: entry.label,
                            currentValue: propertySet.value(for: entry.key),
                            isModified: propertySet.hasOverride(for: entry.key),
                            optionLabel: { option in
                                KabeAppState.cleanPropertyLabel(propertySet.localizedOptionLabel(for: option))
                            },
                            onChange: { newValue in
                                state.updateProperty(newValue, for: entry.key)
                            }
                        )
                    }
                }
            } else if !propertySet.definitions.isEmpty {
                Text("无可调属性")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            }
        }
    }

    private func filteredPropertyEntries(from propertySet: UserPropertySet) -> [CleanedPropertyEntry] {
        var rawEntries: [CleanedPropertyEntry] = []
        for item in propertySet.resolvedVisibleProperties() {
            let key = item.key
            guard let definition = propertySet.definitions[key] else { continue }
            let rawLabel = item.text ?? definition.text ?? key
            let cleanedLabel = KabeAppState.cleanPropertyLabel(rawLabel)
            let stringValue: String? = {
                if case .string(let s)? = propertySet.value(for: key) { return s }
                return nil
            }()
            if KabeAppState.shouldHideProperty(definition, cleanedLabel: cleanedLabel, cleanedValue: stringValue) {
                continue
            }
            let effectiveLabel = cleanedLabel.isEmpty ? key : cleanedLabel
            rawEntries.append(CleanedPropertyEntry(key: key, definition: definition, label: effectiveLabel))
        }

        // Drop empty group headers (groups with no following non-group property before the next group/end).
        var result: [CleanedPropertyEntry] = []
        for (index, entry) in rawEntries.enumerated() {
            if entry.definition.type == .group {
                let hasChildren = rawEntries[(index + 1)...].prefix(while: { $0.definition.type != .group }).isEmpty == false
                if hasChildren {
                    result.append(entry)
                }
            } else {
                result.append(entry)
            }
        }
        return result
    }
}

private struct CleanedPropertyEntry: Identifiable {
    let key: String
    let definition: UserProperty
    let label: String

    var id: String { key }
}

private struct DynamicPropertyRow: View {
    let property: UserProperty
    let label: String
    let currentValue: UserPropertyValue?
    let isModified: Bool
    let optionLabel: (UserPropertyOption) -> String
    let onChange: (UserPropertyValue) -> Void

    var body: some View {
        switch property.type {
        case .group:
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 4)

        case .bool:
            let boolVal: Bool = {
                if case .bool(let b)? = currentValue { return b }
                return false
            }()
            Toggle(isOn: Binding(
                get: { boolVal },
                set: { onChange(.bool($0)) }
            )) {
                propertyTitle
            }
            .toggleStyle(.switch)
            .controlSize(.small)

        case .slider:
            let rawNum: Double = {
                if case .number(let n)? = currentValue { return n }
                return property.minimum ?? 0
            }()
            let minVal = property.minimum ?? min(0, rawNum)
            let maxVal: Double = {
                if let explicitMax = property.maximum, explicitMax > minVal {
                    return explicitMax
                }
                return max(minVal + 1, rawNum > 1 ? rawNum * 2 : 1)
            }()
            let precision = max(0, min(6, property.precision ?? ((property.step ?? 1).truncatingRemainder(dividingBy: 1) == 0 && (maxVal - minVal) >= 10 ? 0 : 2)))
            let clamped = min(max(rawNum, minVal), maxVal)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    propertyTitle
                    Spacer()
                    Text(String(format: "%.\(precision)f", clamped))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let step = property.step, step > 0 {
                    Slider(
                        value: Binding(
                            get: { clamped },
                            set: { onChange(.number($0)) }
                        ),
                        in: minVal...maxVal,
                        step: step
                    )
                    .controlSize(.small)
                } else {
                    Slider(
                        value: Binding(
                            get: { clamped },
                            set: { onChange(.number($0)) }
                        ),
                        in: minVal...maxVal
                    )
                    .controlSize(.small)
                }
            }

        case .color:
            let rgb: (r: Double, g: Double, b: Double) = {
                if case .color(let r, let g, let b)? = currentValue {
                    return (r, g, b)
                }
                return (1, 1, 1)
            }()
            HStack {
                propertyTitle
                Spacer()
                ColorPicker(
                    "",
                    selection: Binding(
                        get: { Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1) },
                        set: { newColor in
                            let nsColor = NSColor(newColor).usingColorSpace(.sRGB) ?? NSColor.white
                            onChange(.color(
                                r: Double(nsColor.redComponent),
                                g: Double(nsColor.greenComponent),
                                b: Double(nsColor.blueComponent)
                            ))
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
            }

        case .combo:
            let options = property.options
            let selectedIndex: Int = {
                if let currentValue,
                   let match = options.firstIndex(where: { $0.value == currentValue }) {
                    return match
                }
                return 0
            }()
            if !options.isEmpty {
                HStack(spacing: 10) {
                    propertyTitle
                    Spacer()
                    Picker(
                        label,
                        selection: Binding(
                            get: { selectedIndex },
                            set: { idx in
                                guard options.indices.contains(idx) else { return }
                                onChange(options[idx].value)
                            }
                        )
                    ) {
                        ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                            let text = optionLabel(option)
                            Text(text.isEmpty ? "\(index + 1)" : text).tag(index)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }
            }

        case .text, .textinput:
            let textVal: String = {
                if case .string(let s)? = currentValue { return KabeAppState.cleanPropertyLabel(s) }
                return ""
            }()
            if property.type == .text && !property.editable {
                HStack {
                    propertyTitle
                    Spacer()
                    Text(textVal.isEmpty ? "—" : textVal)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    propertyTitle
                    TextField(
                        label,
                        text: Binding(
                            get: { textVal },
                            set: { onChange(.string($0)) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                }
            }

        case .file, .directory, .scenetexture, .texture:
            let pathVal: String = {
                if case .string(let s)? = currentValue { return s }
                return ""
            }()
            let isDir = property.type == .directory
            let extensions: [String] = {
                guard let filter = property.filter, !filter.isEmpty else { return [] }
                return filter
                    .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
                    .map { $0.replacingOccurrences(of: "*.", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0 != "*" }
            }()
            HStack(spacing: 8) {
                propertyTitle
                Spacer()

                if !pathVal.isEmpty {
                    Text(URL(fileURLWithPath: pathVal).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Button("选择…") {
                    if let url = openFolderPanel(
                        title: label,
                        canChooseFiles: !isDir,
                        canChooseDirectories: isDir,
                        allowedExtensions: extensions
                    ) {
                        onChange(.string(url.path(percentEncoded: false)))
                    }
                }
                .controlSize(.small)

                if !pathVal.isEmpty {
                    Button {
                        onChange(.string(""))
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

        case .usershortcut, .unknown:
            let displayVal: String = {
                switch currentValue {
                case .string(let s): return s
                case .number(let n): return String(n)
                case .bool(let b): return b ? "是" : "否"
                case .color(let r, let g, let b): return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
                case nil: return "—"
                }
            }()
            HStack {
                propertyTitle
                Spacer()
                Text(displayVal)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var propertyTitle: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.subheadline)
                .lineLimit(1)
            if isModified {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 5, height: 5)
            }
        }
    }
}
