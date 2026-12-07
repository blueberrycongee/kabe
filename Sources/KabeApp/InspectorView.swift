import AppKit
import KabeCore
import SwiftUI

public struct InspectorView: View {
    @Bindable var state: KabeAppState

    public var body: some View {
        Group {
            if let item = state.selectedItem {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerCard(for: item)
                        applyActionBar(for: item)
                        metadataSection(for: item)
                        propertiesSection(for: item)
                    }
                    .padding(16)
                }
            } else {
                ContentUnavailableView(
                    "No Wallpaper Selected",
                    systemImage: "sidebar.right",
                    description: Text("Select a wallpaper from the library to inspect details and customize user properties.")
                )
            }
        }
        .background(.background)
    }

    private func headerCard(for item: WorkshopItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                PreviewThumbnailView(url: item.previewURL, type: item.project.type, maxPixelSize: 720)
                    .frame(height: 170)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                HStack(spacing: 6) {
                    WallpaperTypeBadge(type: item.project.type)
                    if item.project.general.supportsAudioProcessing {
                        Label("Audio", systemImage: "waveform")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .foregroundStyle(.pink)
                            .background(.ultraThickMaterial, in: Capsule())
                    }
                }
                .padding(8)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(state.displayTitle(for: item))
                    .font(.headline)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    if let author = item.project.author, !author.isEmpty {
                        Text("by \(author)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("ID #\(item.id)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatBytes(item.sizeBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            if let desc = item.project.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                Text(desc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }

            if !item.project.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(item.project.tags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.quaternary.opacity(0.6), in: Capsule())
                        }
                    }
                }
            }
        }
    }

    private func applyActionBar(for item: WorkshopItem) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    state.applyWallpaper(item, toDisplay: nil)
                } label: {
                    Label("Apply to Primary", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                if state.displays.count > 1 {
                    Menu {
                        ForEach(state.displays) { display in
                            Button {
                                state.applyWallpaper(item, toDisplay: display.id)
                            } label: {
                                Label(
                                    display.isPrimary ? "\(display.name) (Primary)" : display.name,
                                    systemImage: "display"
                                )
                            }
                        }
                        Divider()
                        Button("Apply to All Displays") {
                            for display in state.displays {
                                state.applyWallpaper(item, toDisplay: display.id)
                            }
                        }
                    } label: {
                        Image(systemName: "display.2")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .help("Apply to a specific display")
                }

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([item.directoryURL])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.bordered)
                .help("Reveal in Finder")
            }

            let activeOn = state.assignedDisplays(for: item)
            if !activeOn.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(.green)
                        .frame(width: 7, height: 7)
                    Text("Active on \(activeOn.map(\.name).joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
            }
        }
    }

    private func metadataSection(for item: WorkshopItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Source")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    Text("Entry File")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(item.project.file.isEmpty ? "—" : item.project.file)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                GridRow {
                    Text("Directory")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(item.directoryURL.path(percentEncoded: false))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private func propertiesSection(for item: WorkshopItem) -> some View {
        if let propertySet = state.currentPropertySet {
            let visibleKeys = propertySet.visibleKeys
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("User Properties")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Reset Defaults") {
                        state.resetSelectedProperties()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .disabled(propertySet.overrides.isEmpty)
                }

                if propertySet.definitions.isEmpty {
                    Text("This wallpaper does not expose customizable user properties.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if visibleKeys.isEmpty {
                    Text("All user properties are currently hidden by condition rules.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleKeys, id: \.self) { key in
                            if let definition = propertySet.definitions[key] {
                                DynamicPropertyRow(
                                    property: definition,
                                    label: propertySet.localizedText(for: key) ?? definition.text ?? key,
                                    currentValue: propertySet.value(for: key),
                                    isModified: propertySet.hasOverride(for: key),
                                    optionLabel: { option in
                                        propertySet.localizedOptionLabel(for: option)
                                    },
                                    onChange: { newValue in
                                        state.updateProperty(newValue, for: key)
                                    }
                                )
                            }
                        }
                    }
                    .padding(12)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }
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
            VStack(alignment: .leading, spacing: 4) {
                Divider()
                    .padding(.top, 4)
                Text(label)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
            }

        case .bool:
            let boolVal: Bool = {
                if case .bool(let b)? = currentValue { return b }
                return false
            }()
            Toggle(isOn: Binding(
                get: { boolVal },
                set: { onChange(.bool($0)) }
            )) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline)
                    if isModified {
                        modifiedDot
                    }
                }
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
                    HStack(spacing: 6) {
                        Text(label)
                            .font(.subheadline)
                        if isModified {
                            modifiedDot
                        }
                    }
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
                } else {
                    Slider(
                        value: Binding(
                            get: { clamped },
                            set: { onChange(.number($0)) }
                        ),
                        in: minVal...maxVal
                    )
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
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline)
                    if isModified {
                        modifiedDot
                    }
                }
                Spacer()
                Text(hexString(r: rgb.r, g: rgb.g, b: rgb.b))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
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
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline)
                    if isModified {
                        modifiedDot
                    }
                }
                if options.isEmpty {
                    Text("No options defined")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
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
                            Text(optionLabel(option)).tag(index)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

        case .text, .textinput:
            let textVal: String = {
                if case .string(let s)? = currentValue { return s }
                return ""
            }()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline)
                    if isModified {
                        modifiedDot
                    }
                }
                if property.type == .text && !property.editable {
                    Text(textVal.isEmpty ? "—" : textVal)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField(
                        label,
                        text: Binding(
                            get: { textVal },
                            set: { onChange(.string($0)) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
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
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline)
                    if isModified {
                        modifiedDot
                    }
                }
                HStack(spacing: 6) {
                    Text(pathVal.isEmpty ? (isDir ? "No folder chosen" : "No file chosen") : pathVal)
                        .font(.caption.monospaced())
                        .foregroundStyle(pathVal.isEmpty ? .tertiary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    Button("Choose…") {
                        if let url = openFolderPanel(
                            title: "Select \(label)",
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
                        .help("Clear path")
                    }
                }
            }

        case .usershortcut, .unknown:
            let displayVal: String = {
                switch currentValue {
                case .string(let s): return s
                case .number(let n): return String(n)
                case .bool(let b): return b ? "true" : "false"
                case .color(let r, let g, let b): return hexString(r: r, g: g, b: b)
                case nil: return "—"
                }
            }()
            HStack {
                Text(label)
                    .font(.subheadline)
                Spacer()
                Text(displayVal)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var modifiedDot: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 6, height: 6)
            .help("Modified from default")
    }

    private func hexString(r: Double, g: Double, b: Double) -> String {
        let ri = Int((min(max(r, 0), 1) * 255).rounded())
        let gi = Int((min(max(g, 0), 1) * 255).rounded())
        let bi = Int((min(max(b, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}
