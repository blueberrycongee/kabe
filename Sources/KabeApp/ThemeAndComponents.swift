import AppKit
import KabeCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Liquid Glass Helpers

public extension View {
    @ViewBuilder
    func kabeGlass<S: InsettableShape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
        }
    }
}

public struct KabeGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

public struct KabeAmbientBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)

            RadialGradient(
                colors: [
                    Color.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    Color.clear,
                ],
                center: .topLeading,
                startRadius: 40,
                endRadius: 680
            )

            RadialGradient(
                colors: [
                    Color.teal.opacity(colorScheme == .dark ? 0.10 : 0.05),
                    Color.clear,
                ],
                center: .bottomTrailing,
                startRadius: 60,
                endRadius: 720
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - Model Display Extensions

extension WallpaperType {
    public var displayName: String {
        switch self {
        case .scene: return "场景"
        case .video: return "视频"
        case .web: return "网页"
        case .application: return "应用"
        case .unknown: return "其他"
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
        case .playing: return "运行中"
        case .pausedByUser: return "已暂停"
        case .pausedByFullscreen: return "全屏暂停"
        case .pausedByOcclusion: return "遮挡暂停"
        case .pausedByBattery: return "省电暂停"
        case .pausedByLockScreen: return "锁屏暂停"
        case .stopped: return "空闲"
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

// MARK: - Shared UI Components

public struct PlaybackStatusPill: View {
    public let state: PlaybackState

    public init(state: PlaybackState) {
        self.state = state
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(state.tintColor)
                .frame(width: 6, height: 6)
            Text(state.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.55), in: Capsule())
    }
}

public struct PreviewThumbnailView: View {
    public let url: URL?
    public let type: WallpaperType
    public var maxPixelSize: Int = 560

    @State private var image: NSImage?
    @State private var didAttemptLoad = false

    public init(url: URL?, type: WallpaperType, maxPixelSize: Int = 560) {
        self.url = url
        self.type = type
        self.maxPixelSize = maxPixelSize
    }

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
                        type.accentColor.opacity(0.24),
                        type.accentColor.opacity(0.08),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: type.symbolName)
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(type.accentColor.opacity(didAttemptLoad ? 0.78 : 0.45))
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

    public init(state: KabeAppState) {
        self.state = state
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("SteamCMD 下载")
                    .font(.headline)
                Spacer()
                if let extractedID {
                    Label(extractedID, systemImage: "checkmark.circle.fill")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.green)
                }
            }

            TextField("输入创意工坊链接或 ID", text: $state.steamCMDInput)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 10) {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            HStack {
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

// MARK: - Utilities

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
