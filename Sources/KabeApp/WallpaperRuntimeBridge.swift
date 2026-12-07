import AppKit
import CoreGraphics
import Foundation
import KabeCore
import KabeDesktop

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
        guard CGSessionCopyCurrentDictionary() != nil else { return [] }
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

@MainActor
public final class LiveDesktopWallpaperBridge: WallpaperRuntimeBridge {
    private let coordinator: DesktopWallpaperCoordinator
    public private(set) var isPaused = false
    public private(set) var isMuted = false
    public var currentPowerPolicy: PowerPolicy { coordinator.powerMonitor.policy }
    public var activeDisplayIDs: Set<String> { Set(coordinator.renderersByDisplay.keys.map(\.description)) }

    static func makeDefault(configStore: KabeConfigStore?) -> any WallpaperRuntimeBridge {
        guard CGSessionCopyCurrentDictionary() != nil, !NSScreen.screens.isEmpty else {
            return DefaultWallpaperRuntimeBridge(configStore: configStore)
        }
        _ = NSApplication.shared
        return LiveDesktopWallpaperBridge(coordinator: DesktopWallpaperCoordinator(configStore: configStore))
    }

    public init(coordinator: DesktopWallpaperCoordinator) {
        self.coordinator = coordinator
    }

    public func activateWallpaper(_ item: WorkshopItem, onDisplay displayID: String,
                                  properties: [String: UserPropertyValue]) async throws {
        guard let id = UInt32(displayID) else { throw KabeError.fileNotFound("Display \(displayID)") }
        let renderer = try await coordinator.loadWallpaper(
            project: item.project, resourceProvider: .directory(item.directoryURL), for: DisplayID(id),
            wallpaperID: item.id, persist: true)
        renderer.updateUserProperties(properties)
        coordinator.start()
    }

    func restore(_ reference: ActiveWallpaperReference, onDisplay displayID: String) async throws {
        guard let directory = reference.directoryURL, let id = UInt32(displayID) else {
            throw KabeError.fileNotFound("No wallpaper directory for display \(displayID)")
        }
        let project = try WallpaperProject(contentsOf: directory.appendingPathComponent("project.json"))
        try await coordinator.loadWallpaper(project: project, resourceProvider: .directory(directory),
                                            for: DisplayID(id), wallpaperID: reference.wallpaperID)
        coordinator.start()
    }

    public func stopWallpaper(onDisplay displayID: String) async {
        guard let id = UInt32(displayID) else { return }
        coordinator.unloadWallpaper(for: DisplayID(id), persist: true)
        if coordinator.renderersByDisplay.isEmpty { coordinator.stop() }
    }

    public func stopAllWallpapers() async {
        for display in coordinator.windowManager.displays { coordinator.unloadWallpaper(for: display.id) }
        coordinator.stop()
        _ = try? coordinator.configStore?.update { $0.activeWallpapersByDisplay.removeAll() }
    }

    public func updateUserProperties(_ properties: [String: UserPropertyValue], forWallpaper wallpaperID: String,
                                     onDisplay displayID: String?) async {
        for (id, wallpaper) in coordinator.wallpaperIDsByDisplay
        where wallpaper == wallpaperID && (displayID == nil || displayID == id.description) {
            coordinator.updateUserProperties(properties, for: id)
        }
    }

    public func setPaused(_ paused: Bool) async { isPaused = paused; coordinator.setUserPaused(paused) }
    public func setMuted(_ muted: Bool) async { isMuted = muted; coordinator.setUserMuted(muted) }
    public func applyPowerPolicy(_ policy: PowerPolicy) async { coordinator.updatePowerPolicy(policy, persist: true) }
    public func currentMetrics() async -> PerformanceMetrics { coordinator.currentMetrics() }
}

/// Configuration-only fallback for processes without a graphical login session.
@MainActor
public final class DefaultWallpaperRuntimeBridge: WallpaperRuntimeBridge {
    private let configStore: KabeConfigStore?
    private var activeByDisplay: [String: ActiveWallpaperReference] = [:]
    private var paused = false
    private var muted = false
    private var powerPolicy: PowerPolicy

    private let telemetry = TelemetryCollector()

    public init(configStore: KabeConfigStore?) {
        self.configStore = configStore
        let config = configStore?.configuration ?? KabeConfiguration()
        self.activeByDisplay = config.activeWallpapersByDisplay
        self.powerPolicy = config.powerPolicy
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
        telemetry.metrics()
    }
}
