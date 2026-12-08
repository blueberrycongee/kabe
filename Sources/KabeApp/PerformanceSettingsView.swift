import AppKit
import KabeCore
import SwiftUI

extension PowerPolicy.PauseBehavior {
    public var displayTitle: String {
        switch self {
        case .pause: return "暂停"
        case .throttleFPS: return "降帧"
        case .keepRunning: return "继续"
        }
    }
}

public struct PerformanceSettingsView: View {
    @Bindable var state: KabeAppState

    private let targetFPSOptions = [30, 60, 120]
    private let batteryFPSOptions = [15, 24, 30, 60]
    private let pauseBehaviors: [PowerPolicy.PauseBehavior] = [.pause, .throttleFPS, .keepRunning]

    public init(state: KabeAppState) {
        self.state = state
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                telemetryPills
                steamResourcesGroup
                generalPlaylistGroup
                powerPolicyGroup
                pathsGroup
            }
            .padding(.top, 70)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var telemetryPills: some View {
        KabeGlassContainer(spacing: 12) {
            HStack(spacing: 12) {
                statusCapsule(
                    title: "FPS",
                    value: state.metrics.fps > 0 ? String(format: "%.0f", state.metrics.fps) : "0",
                    systemImage: "speedometer",
                    tint: .green
                )

                statusCapsule(
                    title: "CPU",
                    value: String(format: "%.1f%%", state.metrics.cpuUsagePercent),
                    systemImage: "cpu",
                    tint: .orange
                )

                statusCapsule(
                    title: "内存",
                    value: String(format: "%.0f MB", state.metrics.memoryMB),
                    systemImage: "memorychip",
                    tint: .purple
                )
            }
        }
    }

    private func statusCapsule(title: String, value: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 20)

            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Spacer()

            Text(value)
                .font(.system(.title3, design: .rounded, weight: .semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .kabeGlass(in: Capsule())
    }

    private var steamResourcesGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Steam 与共享资源")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "shippingbox.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                        .frame(width: 28, height: 28)
                        .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Wallpaper Engine 共享资源")
                            .font(.subheadline.weight(.semibold))

                        if let resolved = state.resolvedEffectiveAssetsPath {
                            Text(resolved.path(percentEncoded: false))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("未检测到官方 assets 目录；Kabe 会自动使用内置纯净特效实现。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 12)

                    Label(
                        state.resolvedEffectiveAssetsPath == nil
                            ? "已就绪 · 内置 \(state.builtinEffectCount)+ 特效引擎，可选配 Steam 官方资源"
                            : "已启用 Steam 官方共享资源",
                        systemImage: "checkmark.seal.fill"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.green.opacity(0.11), in: Capsule())
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                rowDivider

                HStack(spacing: 10) {
                    Button("选择 assets 目录…") {
                        if let folder = openFolderPanel(title: "选择 wallpaper_engine/assets 目录") {
                            state.setAssetsPath(folder)
                        }
                    }
                    .controlSize(.small)

                    Button("Steam 助手…") {
                        state.showingSteamCMDSheet = true
                    }
                    .controlSize(.small)

                    if state.assetsPath != nil {
                        Button("恢复自动检测") {
                            state.setAssetsPath(nil)
                        }
                        .controlSize(.small)
                    }

                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .background(.background.secondary.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.quaternary.opacity(0.7), lineWidth: 0.75)
            )
        }
    }

    private var generalPlaylistGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("通用与播放列表")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("开机自动启动")
                            .font(.subheadline)
                        Text(state.launchAtLoginErrorMessage ?? state.launchAtLoginStatus.detailMessage)
                            .font(.caption)
                            .foregroundStyle(state.launchAtLoginErrorMessage == nil ? Color.secondary : Color.orange)
                            .lineLimit(2)
                    }
                    Spacer()
                    if state.launchAtLoginStatus == .requiresApproval {
                        Button("打开系统设置") {
                            state.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                    }
                    Toggle("", isOn: Binding(
                        get: { state.launchAtLoginStatus.isEnabled || state.launchAtLoginStatus == .requiresApproval },
                        set: { state.setLaunchAtLoginEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                rowDivider

                settingRow(title: "关闭主窗口时隐藏程序坞图标") {
                    Toggle("", isOn: Binding(
                        get: { state.hideDockIconWhenClosed },
                        set: { state.updateHideDockIconWhenClosed($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                rowDivider

                settingRow(title: "定时轮播") {
                    Toggle("", isOn: playlistBinding(\.enabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                if state.playlist.enabled {
                    rowDivider

                    settingRow(title: "轮播间隔") {
                        Picker("轮播间隔", selection: playlistBinding(\.intervalMinutes)) {
                            ForEach(WallpaperPlaylistConfig.allowedIntervalMinutes, id: \.self) { minutes in
                                Text("\(minutes) 分钟").tag(minutes)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 244)
                    }

                    rowDivider

                    settingRow(title: "随机顺序") {
                        Toggle("", isOn: playlistBinding(\.shuffle))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    rowDivider

                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("仅播收藏")
                                .font(.subheadline)
                            Text("当前收藏 \(state.favoriteItemCount) 项，可轮换 \(state.playlistCandidateCount) 项")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: playlistBinding(\.favoritesOnly))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .background(.background.secondary.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.quaternary.opacity(0.7), lineWidth: 0.75)
            )
        }
    }

    private var powerPolicyGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("性能与电源")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)

                Spacer()

                if state.powerPolicy != .balanced {
                    Button("恢复默认") {
                        state.updatePowerPolicy(.balanced)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                }
            }

            VStack(spacing: 0) {
                settingRow(title: "帧率") {
                    Picker("帧率", selection: normalizedTargetFPSBinding) {
                        ForEach(targetFPSOptions, id: \.self) { fps in
                            Text("\(fps)").tag(fps)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 196)
                }

                rowDivider

                settingRow(title: "电池帧率") {
                    Picker("电池帧率", selection: normalizedBatteryFPSBinding) {
                        ForEach(batteryFPSOptions, id: \.self) { fps in
                            Text("\(fps)").tag(fps)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }

                rowDivider

                settingRow(title: "前台应用时") {
                    Picker("前台应用时", selection: policyBinding(\.focusedAppAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }

                rowDivider

                settingRow(title: "全屏时") {
                    Picker("全屏时", selection: policyBinding(\.fullscreenAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }

                rowDivider

                settingRow(title: "遮挡时") {
                    Picker("遮挡时", selection: policyBinding(\.occludedDesktopAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }

                rowDivider

                settingRow(title: "低电量") {
                    Picker("低电量", selection: policyBinding(\.lowPowerModeAction)) {
                        ForEach(pauseBehaviors, id: \.self) { behavior in
                            Text(behavior.displayTitle).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }

                rowDivider

                settingRow(title: "其他音频时静音") {
                    Toggle("", isOn: policyBinding(\.muteWhenOtherAudioPlays))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                rowDivider

                settingRow(title: "缩放") {
                    HStack(spacing: 10) {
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
                        .frame(width: 170)
                        .controlSize(.small)

                        Text("\(Int((state.powerPolicy.resolutionScale * 100).rounded()))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }
            .background(.background.secondary.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.quaternary.opacity(0.7), lineWidth: 0.75)
            )
        }
    }

    private var pathsGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("路径")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)

                Spacer()

                Button {
                    if let folder = openFolderPanel(title: "添加壁纸目录") {
                        state.addCustomWorkshopPath(folder)
                    }
                } label: {
                    Label("添加目录", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
            }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("壁纸库目录")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(state.defaultWorkshopPaths.count + state.customWorkshopPaths.count) 个")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                ForEach(state.defaultWorkshopPaths, id: \.self) { url in
                    rowDivider
                    directoryRow(url: url, isCustom: false)
                }

                ForEach(state.customWorkshopPaths, id: \.self) { url in
                    rowDivider
                    directoryRow(url: url, isCustom: true)
                }
            }
            .background(.background.secondary.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.quaternary.opacity(0.7), lineWidth: 0.75)
            )
        }
    }

    private func directoryRow(url: URL, isCustom: Bool) -> some View {
        let exists = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        return HStack(spacing: 10) {
            Circle()
                .fill(exists ? .green : .secondary.opacity(0.4))
                .frame(width: 6, height: 6)

            Text(url.path(percentEncoded: false))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("在访达中显示")

            if isCustom {
                Button(role: .destructive) {
                    state.removeCustomWorkshopPath(url)
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("移除")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var rowDivider: some View {
        Divider().padding(.horizontal, 14)
    }

    private func settingRow<Control: View>(
        title: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 16) {
            Text(title)
                .font(.subheadline)
            Spacer()
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var normalizedTargetFPSBinding: Binding<Int> {
        Binding(
            get: {
                let current = state.powerPolicy.targetFPS
                if targetFPSOptions.contains(current) { return current }
                return targetFPSOptions.min(by: { abs($0 - current) < abs($1 - current) }) ?? 60
            },
            set: { newValue in
                var copy = state.powerPolicy
                copy.targetFPS = newValue
                state.updatePowerPolicy(copy)
            }
        )
    }

    private var normalizedBatteryFPSBinding: Binding<Int> {
        Binding(
            get: {
                let current = state.powerPolicy.batteryFPS
                if batteryFPSOptions.contains(current) { return current }
                return batteryFPSOptions.min(by: { abs($0 - current) < abs($1 - current) }) ?? 30
            },
            set: { newValue in
                var copy = state.powerPolicy
                copy.batteryFPS = newValue
                state.updatePowerPolicy(copy)
            }
        )
    }

    private func playlistBinding<Value>(_ keyPath: WritableKeyPath<WallpaperPlaylistConfig, Value>) -> Binding<Value> {
        Binding(
            get: { state.playlist[keyPath: keyPath] },
            set: { newValue in
                var copy = state.playlist
                copy[keyPath: keyPath] = newValue
                state.updatePlaylist(copy)
            }
        )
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
