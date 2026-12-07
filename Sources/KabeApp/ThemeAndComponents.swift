import AppKit
import KabeCore
import SwiftUI
import UniformTypeIdentifiers

extension WallpaperType {
    public var displayName: String {
        switch self {
        case .scene: return "Scene"
        case .video: return "Video"
        case .web: return "Web"
        case .application: return "App"
        case .unknown: return "Other"
        }
    }

    public var symbolName: String {
        switch self {
        case .scene: return "cube.transparent"
        case .video: return "film"
        case .web: return "globe"
        case .application: return "app.dashed"
        case .unknown: return "doc"
        }
    }

    public var accentColor: Color {
        switch self {
        case .scene: return .indigo
        case .video: return .teal
        case .web: return .blue
        case .application: return .orange
        case .unknown: return .secondary
        }
    }
}

extension PlaybackState {
    public var label: String {
        switch self {
        case .playing: return "Playing"
        case .pausedByUser: return "Paused"
        case .pausedByFullscreen: return "Paused (Fullscreen)"
        case .pausedByOcclusion: return "Paused (Occluded)"
        case .pausedByBattery: return "Paused (Low Power)"
        case .pausedByLockScreen: return "Paused (Locked)"
        case .stopped: return "Idle"
        }
    }

    public var tintColor: Color {
        switch self {
        case .playing: return .green
        case .pausedByUser, .pausedByFullscreen, .pausedByOcclusion, .pausedByBattery, .pausedByLockScreen:
            return .orange
        case .stopped: return .secondary
        }
    }
}

public struct WallpaperTypeBadge: View {
    public let type: WallpaperType
    public var compact: Bool = false

    public var body: some View {
        Label {
            Text(type.displayName)
                .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
        } icon: {
            Image(systemName: type.symbolName)
                .font(compact ? .caption2 : .caption)
        }
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 3 : 4)
        .foregroundStyle(type.accentColor)
        .background(type.accentColor.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(type.accentColor.opacity(0.25), lineWidth: 0.5))
    }
}

public struct PlaybackStatusPill: View {
    public let state: PlaybackState

    public var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.tintColor)
                .frame(width: 7, height: 7)
            Text(state.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.65), in: Capsule())
    }
}

public struct PreviewThumbnailView: View {
    public let url: URL?
    public let type: WallpaperType
    public var maxPixelSize: Int = 560

    @State private var image: NSImage?
    @State private var didAttemptLoad = false

    public var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity.animation(.easeOut(duration: 0.18)))
            } else {
                LinearGradient(
                    colors: [
                        type.accentColor.opacity(0.22),
                        type.accentColor.opacity(0.06),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                VStack(spacing: 6) {
                    Image(systemName: type.symbolName)
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(type.accentColor.opacity(0.8))
                    if didAttemptLoad {
                        Text(type.displayName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .clipped()
        .task(id: url) {
            image = nil
            didAttemptLoad = false
            guard let url else {
                didAttemptLoad = true
                return
            }
            let cgImage = await PreviewImageCache.shared.thumbnail(for: url, maxPixelSize: maxPixelSize)
            if let cgImage {
                image = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
            didAttemptLoad = true
        }
    }
}

public struct MetricTileCard: View {
    public let title: String
    public let value: String
    public let subtitle: String
    public let systemImage: String
    public var tint: Color = .accentColor

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: systemImage)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(value)
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.16), lineWidth: 1)
        )
    }
}

public struct SteamCMDAssistantSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: KabeAppState
    @State private var copied = false

    private var extractedID: String? {
        KabeAppState.extractWorkshopID(from: state.steamCMDInput)
    }

    private var command: String {
        KabeAppState.steamCMDCommand(for: state.steamCMDInput)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SteamCMD Workshop Downloader")
                        .font(.headline)
                    Text("Download any Wallpaper Engine Workshop item (AppID 431960) without running Windows Steam.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Workshop URL or Item ID")
                    .font(.subheadline.weight(.medium))
                TextField("e.g. https://steamcommunity.com/sharedfiles/filedetails/?id=123456789 or 123456789", text: $state.steamCMDInput)
                    .textFieldStyle(.roundedBorder)
                if let extractedID {
                    Label("Detected Workshop ID: \(extractedID)", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if !state.steamCMDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Label("Enter a numeric Workshop ID or Steam Workshop URL", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Generated Command")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.8))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy Command", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Text(command)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("After Downloading")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("SteamCMD saves items under ~/Library/Application Support/Steam/steamapps/workshop/content/431960/<id> or your SteamCMD steamapps directory. Click Refresh or drag the downloaded folder into Kabe.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack {
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}

public func formatBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useKB, .useMB, .useGB]
    return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
}

@MainActor
public func openFolderPanel(
    title: String,
    canChooseFiles: Bool = false,
    canChooseDirectories: Bool = true,
    allowedExtensions: [String] = []
) -> URL? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.canChooseFiles = canChooseFiles
    panel.canChooseDirectories = canChooseDirectories
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    if !allowedExtensions.isEmpty {
        panel.allowedContentTypes = allowedExtensions.compactMap { ext in
            .init(filenameExtension: ext.trimmingCharacters(in: CharacterSet(charactersIn: ". ")))
        }
    }
    return panel.runModal() == .OK ? panel.url : nil
}
