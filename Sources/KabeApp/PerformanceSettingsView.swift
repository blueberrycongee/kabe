import AppKit
import KabeCore
import SwiftUI

extension PowerPolicy.PauseBehavior {
    public var displayTitle: String {
        switch self {
        case .keepRunning: return "Keep Running"
        case .throttleFPS: return "Throttle FPS"
        case .pause: return "Pause (0% GPU)"
        }
    }
}

public struct PerformanceSettingsView: View {
    @Bindable var state: KabeAppState

    private let targetFPSOptions = [24, 30, 60, 120]
    private let batteryFPSOptions = [15, 24, 30, 60]
    private let pauseBehaviors: [PowerPolicy.PauseBehavior] = [.pause, .throttleFPS, .keepRunning]

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                telemetryHUD
                powerPolicySection
                officialAssetsSection
                workshopDirectoriesSection
            }
            .padding(22)
        }
        .background(.background)
    }

    private var telemetryHUD: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live Telemetry")
                        .font(.title2.weight(.semibold))
                    Text("Real-time engine frame pacing and resource footprint")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                PlaybackStatusPill(state: state.metrics.activePlaybackState)

                Button {
                    state.togglePaused()
                } label: {
                    Label(state.isPaused ? "Resume" : "Pause", systemImage: state.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    state.toggleMuted()
                } label: {
                    Label(state.isMuted ? "Unmute" : "Mute", systemImage: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(.bordered)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 185), spacing: 12)], spacing: 12) {
                MetricTileCard(
                    title: "Frame Rate",
                    value: state.metrics.fps > 0 ? String(format: "%.0f FPS", state.metrics.fps) : "0 FPS",
                    subtitle: "Target: \(state.powerPolicy.targetFPS) FPS",
                    systemImage: "speedometer",
                    tint: .green
                )

                MetricTileCard(
                    title: "Frame Time",
                    value: state.metrics.frameTimeMsP50 > 0 ? String(format: "%.1f ms", state.metrics.frameTimeMsP50) : "—",
                    subtitle: state.metrics.frameTimeMsP95 > 0 ? String(format: "P95: %.1f ms", state.metrics.frameTimeMsP95) : "Suspended",
                    systemImage: "waveform.path.ecg",
                    tint: .blue
                )

                MetricTileCard(
                    title: "CPU Usage",
                    value: String(format: "%.1f%%", state.metrics.cpuUsagePercent),
                    subtitle: "Process threads",
                    systemImage: "cpu",
                    tint: .orange
                )

                MetricTileCard(
                    title: "Memory",
                    value: String(format: "%.1f MB", state.metrics.memoryMB),
                    subtitle: "Resident footprint",
                    systemImage: "memorychip",
                    tint: .purple
                )
            }
        }
    }

    private var powerPolicySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Performance & Power Policy")
                    .font(.headline)
                Spacer()
                Button("Restore Balanced Defaults") {
                    state.updatePowerPolicy(.balanced)
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .disabled(state.powerPolicy == .balanced)
            }

            VStack(spacing: 0) {
                settingRow(
                    title: "Target Frame Rate",
                    subtitle: "Maximum render cadence when plugged into power"
                ) {
                    Picker("Target FPS", selection: policyBinding(\.targetFPS)) {
                        ForEach(targetFPSOptions, id: \.self) { fps in
                            Text("\(fps) FPS").tag(fps)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                Divider().padding(.horizontal, 14)

                settingRow(
                    title: "Battery Frame Rate",
                    subtitle: "Throttled frame rate when operating on battery"
                ) {
                    Picker("Battery FPS", selection: policyBinding(\.batteryFPS)) {
                        ForEach(batteryFPSOptions, id: \.self) { fps in
                            Text("\(fps) FPS").tag(fps)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                Divider().padding(.horizontal, 14)

                settingRow(
                    title: "Fullscreen Application",
                    subtitle: "Action when another app enters native macOS fullscreen"
                ) {
                    Picker("Fullscreen Action", selection: policyBinding(\.fullscreenAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                Divider().padding(.horizontal, 14)

                settingRow(
                    title: "Occluded Desktop",
                    subtitle: "Action when windows completely cover the desktop"
                ) {
                    Picker("Occluded Desktop Action", selection: policyBinding(\.occludedDesktopAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                Divider().padding(.horizontal, 14)

                settingRow(
                    title: "macOS Low Power Mode",
                    subtitle: "Behavior when System Settings Low Power Mode is active"
                ) {
                    Picker("Low Power Mode", selection: policyBinding(\.lowPowerModeAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                Divider().padding(.horizontal, 14)

                settingRow(
                    title: "Mute When Other Audio Plays",
                    subtitle: "Automatically silence wallpaper audio when music or video is playing"
                ) {
                    Toggle("", isOn: policyBinding(\.muteWhenOtherAudioPlays))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().padding(.horizontal, 14)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Render Resolution Scale")
                                .font(.subheadline.weight(.medium))
                            Text("Lower internal render resolution to save GPU bandwidth on 4K/5K displays")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(Int((state.powerPolicy.resolutionScale * 100).rounded()))%")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 52, alignment: .trailing)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(state.powerPolicy.resolutionScale) },
                            set: { newValue in
                                var copy = state.powerPolicy
                                copy.resolutionScale = Float(min(max(newValue, 0.5), 1.0))
                                state.updatePowerPolicy(copy)
                            }
                        ),
                        in: 0.5...1.0,
                        step: 0.05
                    )
                }
                .padding(14)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var officialAssetsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Wallpaper Engine Official Assets")
                .font(.headline)

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: state.usingBuiltinEffectsFallback ? "sparkles" : "checkmark.seal.fill")
                        .font(.title3)
                        .foregroundStyle(state.usingBuiltinEffectsFallback ? .orange : .green)
                        .frame(width: 26)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(
                            state.usingBuiltinEffectsFallback
                            ? "Using Built-in \(state.builtinEffectCount) Effects Fallback (MIT)"
                            : "Official Wallpaper Engine Assets Connected"
                        )
                        .font(.subheadline.weight(.semibold))

                        if let resolved = state.resolvedEffectiveAssetsPath {
                            Text(resolved.path(percentEncoded: false))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        } else {
                            Text("No official Steam assets/ folder configured or detected. Kabe's built-in \(state.builtinEffectCount) MIT-licensed effects and base shaders remain active automatically.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()
                }

                HStack(spacing: 8) {
                    Button("Choose assets/ Folder…") {
                        if let folder = openFolderPanel(title: "Select Wallpaper Engine assets/ Folder") {
                            state.setAssetsPath(folder)
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("Auto-Detect") {
                        state.setAssetsPath(nil)
                    }
                    .buttonStyle(.bordered)

                    if state.assetsPath != nil {
                        Button("Clear Override") {
                            state.setAssetsPath(nil)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .padding(14)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var workshopDirectoriesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Workshop Scan Directories")
                    .font(.headline)
                Spacer()
                Button {
                    if let folder = openFolderPanel(title: "Add Workshop Scan Directory") {
                        state.addCustomWorkshopPath(folder)
                    }
                } label: {
                    Label("Add Folder…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }

            VStack(spacing: 0) {
                ForEach(state.defaultWorkshopPaths, id: \.self) { url in
                    HStack(spacing: 10) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.path(percentEncoded: false))
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("Auto-detected Steam Workshop root")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? "Exists" : "Missing")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? .green : .secondary)
                    }
                    .padding(12)

                    if url != state.defaultWorkshopPaths.last || !state.customWorkshopPaths.isEmpty {
                        Divider().padding(.horizontal, 12)
                    }
                }

                ForEach(state.customWorkshopPaths, id: \.self) { url in
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.path(percentEncoded: false))
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("Custom directory")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")

                        Button(role: .destructive) {
                            state.removeCustomWorkshopPath(url)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove directory")
                    }
                    .padding(12)

                    if url != state.customWorkshopPaths.last {
                        Divider().padding(.horizontal, 12)
                    }
                }
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func settingRow<Control: View>(
        title: String,
        subtitle: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            control()
        }
        .padding(14)
    }

    private func policyBinding<Value>(_ keyPath: WritableKeyPath<PowerPolicy, Value>) -> Binding<Value> {
        Binding(
            get: { state.powerPolicy[keyPath: keyPath] },
            set: { newValue in
                var copy = state.powerPolicy
                copy[keyPath: keyPath] = newValue
                state.updatePowerPolicy(copy)
            }
        )
    }
}
