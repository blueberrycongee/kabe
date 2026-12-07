import AppKit
import CoreGraphics
import Darwin
import Foundation
import KabeCore

public enum WallpaperDisplayMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case independent
    case mirror
    case span

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .independent: return "Independent"
        case .mirror: return "Mirror Primary"
        case .span: return "Span Displays"
        }
    }

    public var subtitle: String {
        switch self {
        case .independent: return "Assign a distinct wallpaper to each display"
        case .mirror: return "Show the primary wallpaper across all displays"
        case .span: return "Extend one wallpaper canvas across your display layout"
        }
    }
}

public struct DisplayScreenInfo: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayID: CGDirectDisplayID
    public let name: String
    public let frame: CGRect
    public let visibleFrame: CGRect
    public let scaleFactor: CGFloat
    public let isPrimary: Bool
    public let isBuiltIn: Bool

    public var pixelWidth: Int {
        Int((frame.width * scaleFactor).rounded())
    }

    public var pixelHeight: Int {
        Int((frame.height * scaleFactor).rounded())
    }

    public var resolutionLabel: String {
        let scaleText = scaleFactor > 1 ? " @\(Int(scaleFactor))x" : ""
        return "\(pixelWidth) × \(pixelHeight)\(scaleText)"
    }

    @MainActor
    public static func currentScreens() -> [DisplayScreenInfo] {
        let screens = NSScreen.screens
        var results: [DisplayScreenInfo] = []
        results.reserveCapacity(screens.count)

        for (index, screen) in screens.enumerated() {
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let displayID = CGDirectDisplayID(number?.uint32Value ?? UInt32(index + 1))
            let isPrimary = CGDisplayIsMain(displayID) != 0 || (index == 0 && screens.allSatisfy {
                let n = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                return CGDisplayIsMain(CGDirectDisplayID(n?.uint32Value ?? 0)) == 0
            })
            let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
            results.append(
                DisplayScreenInfo(
                    id: String(displayID),
                    displayID: displayID,
                    name: screen.localizedName,
                    frame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    scaleFactor: screen.backingScaleFactor,
                    isPrimary: isPrimary,
                    isBuiltIn: isBuiltIn
                )
            )
        }
        return results
    }
}

/// Bridge protocol decoupling the SwiftUI Control Center from the active desktop renderer.
/// Phase 3 replaces `DefaultWallpaperRuntimeBridge` with `DesktopWallpaperCoordinator` + `KabeScene`.
@MainActor
public protocol WallpaperRuntimeBridge: AnyObject {
    var isPaused: Bool { get }
    var isMuted: Bool { get }
    var currentPowerPolicy: PowerPolicy { get }
    var activeDisplayIDs: Set<String> { get }

    func activateWallpaper(
        _ item: WorkshopItem,
        onDisplay displayID: String,
        properties: [String: UserPropertyValue]
    ) async throws
    func stopWallpaper(onDisplay displayID: String) async
    func stopAllWallpapers() async
    func updateUserProperties(
        _ properties: [String: UserPropertyValue],
        forWallpaper wallpaperID: String,
        onDisplay displayID: String?
    ) async
    func setPaused(_ paused: Bool) async
    func setMuted(_ muted: Bool) async
    func applyPowerPolicy(_ policy: PowerPolicy) async
    func currentMetrics() async -> PerformanceMetrics
}

/// Default runtime bridge backed by `KabeConfigStore` and live process telemetry.
/// Ready to be swapped for `DesktopWallpaperCoordinator` in Phase 3 without UI changes.
@MainActor
public final class DefaultWallpaperRuntimeBridge: WallpaperRuntimeBridge {
    private let configStore: KabeConfigStore?
    private var activeByDisplay: [String: ActiveWallpaperReference] = [:]
    private var paused = false
    private var muted = false
    private var powerPolicy: PowerPolicy

    private var lastCPUSampleTime: TimeInterval
    private var lastCPUTotalSeconds: Double
    private var cachedCPUPercent: Double = 0

    public init(configStore: KabeConfigStore?) {
        self.configStore = configStore
        let config = configStore?.configuration ?? KabeConfiguration()
        self.activeByDisplay = config.activeWallpapersByDisplay
        self.powerPolicy = config.powerPolicy
        self.lastCPUSampleTime = ProcessInfo.processInfo.systemUptime
        self.lastCPUTotalSeconds = Self.readProcessCPUTimeSeconds()
    }

    public var isPaused: Bool { paused }
    public var isMuted: Bool { muted }
    public var currentPowerPolicy: PowerPolicy { powerPolicy }
    public var activeDisplayIDs: Set<String> { Set(activeByDisplay.keys) }

    public func activateWallpaper(
        _ item: WorkshopItem,
        onDisplay displayID: String,
        properties: [String: UserPropertyValue]
    ) async throws {
        let ref = ActiveWallpaperReference(wallpaperID: item.id, directoryURL: item.directoryURL)
        activeByDisplay[displayID] = ref
        try configStore?.update { config in
            config.setActiveWallpaper(ref, forDisplay: displayID)
            for (key, value) in properties {
                config.setPropertyOverride(value, key: key, wallpaperID: item.id)
            }
        }
    }

    public func stopWallpaper(onDisplay displayID: String) async {
        activeByDisplay.removeValue(forKey: displayID)
        _ = try? configStore?.update { config in
            config.setActiveWallpaper(nil, forDisplay: displayID)
        }
    }

    public func stopAllWallpapers() async {
        activeByDisplay.removeAll()
        _ = try? configStore?.update { config in
            config.activeWallpapersByDisplay.removeAll()
        }
    }

    public func updateUserProperties(
        _ properties: [String: UserPropertyValue],
        forWallpaper wallpaperID: String,
        onDisplay displayID: String?
    ) async {
        _ = displayID
        _ = try? configStore?.update { config in
            config.clearPropertyOverrides(for: wallpaperID)
            for (key, value) in properties {
                config.setPropertyOverride(value, key: key, wallpaperID: wallpaperID)
            }
        }
    }

    public func setPaused(_ paused: Bool) async {
        self.paused = paused
    }

    public func setMuted(_ muted: Bool) async {
        self.muted = muted
    }

    public func applyPowerPolicy(_ policy: PowerPolicy) async {
        self.powerPolicy = policy
        _ = try? configStore?.update { config in
            config.powerPolicy = policy
        }
    }

    public func currentMetrics() async -> PerformanceMetrics {
        let memoryMB = Self.readProcessMemoryMB()
        let cpuPercent = sampleCPUPercent()
        let hasActive = !activeByDisplay.isEmpty

        let playbackState: PlaybackState
        if !hasActive {
            playbackState = .stopped
        } else if paused {
            playbackState = .pausedByUser
        } else if ProcessInfo.processInfo.isLowPowerModeEnabled && powerPolicy.lowPowerModeAction == .pause {
            playbackState = .pausedByBattery
        } else {
            playbackState = .playing
        }

        let effectiveFPS: Double
        switch playbackState {
        case .playing:
            if ProcessInfo.processInfo.isLowPowerModeEnabled && powerPolicy.lowPowerModeAction == .throttleFPS {
                effectiveFPS = Double(max(1, min(powerPolicy.targetFPS, powerPolicy.batteryFPS)))
            } else {
                effectiveFPS = Double(max(1, powerPolicy.targetFPS))
            }
        default:
            effectiveFPS = 0
        }

        let frameMs = effectiveFPS > 0 ? 1000.0 / effectiveFPS : 0
        return PerformanceMetrics(
            fps: effectiveFPS,
            frameTimeMsP50: frameMs,
            frameTimeMsP95: frameMs > 0 ? frameMs * 1.08 : 0,
            cpuUsagePercent: cpuPercent,
            memoryMB: memoryMB,
            activePlaybackState: playbackState
        )
    }

    private func sampleCPUPercent() -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastCPUSampleTime
        guard elapsed >= 0.25 else { return cachedCPUPercent }
        let currentCPU = Self.readProcessCPUTimeSeconds()
        let deltaCPU = max(0, currentCPU - lastCPUTotalSeconds)
        lastCPUSampleTime = now
        lastCPUTotalSeconds = currentCPU
        cachedCPUPercent = min(100.0 * Double(ProcessInfo.processInfo.activeProcessorCount), (deltaCPU / elapsed) * 100.0)
        return cachedCPUPercent
    }

    private static func readProcessMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private static func readProcessCPUTimeSeconds() -> Double {
        var info = task_thread_times_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000.0
        let sys = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000.0
        return user + sys
    }
}
