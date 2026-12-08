import Foundation
import KabeCore

/// Runtime bridge used inside the out-of-process Control Center UI (`Kabe --control-center`).
/// Forwards all wallpaper, property, and power commands over local Unix-socket IPC to the
/// lightweight background Kabe desktop engine process so closing the Control Center window
/// immediately terminates the UI process and returns 100% of SwiftUI/WKWebView RAM to macOS.
private struct IPCBridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
public final class IPCWallpaperRuntimeBridge: WallpaperRuntimeBridge {
    private let client: KabeIPCClient
    public private(set) var isPaused = false
    public private(set) var isMuted = false
    public private(set) var currentPowerPolicy: PowerPolicy = .balanced
    public private(set) var activeDisplayIDs: Set<String> = []
    public private(set) var daemonPID: Int32?
    public private(set) var isConnectedToDaemon = false
    private var lastMetrics: PerformanceMetrics = .zero

    public init(client: KabeIPCClient = KabeIPCClient()) {
        self.client = client
    }

    public func syncSnapshot() async -> KabeIPCWallpaperSnapshot? {
        do {
            let response = try await client.send(.getSnapshot, timeout: 2.0)
            if case .snapshot(let snap) = response {
                applySnapshot(snap)
                return snap
            }
        } catch {
            isConnectedToDaemon = false
        }
        return nil
    }

    private func applySnapshot(_ snap: KabeIPCWallpaperSnapshot) {
        isConnectedToDaemon = true
        daemonPID = snap.daemonPID
        isPaused = snap.isPaused
        isMuted = snap.isMuted
        currentPowerPolicy = snap.powerPolicy
        activeDisplayIDs = Set(snap.activeWallpaperIDs.keys.map(String.init))
        lastMetrics = snap.metrics
    }

    public func activateWallpaper(
        _ item: WorkshopItem,
        onDisplay displayID: String,
        properties: [String: UserPropertyValue]
    ) async throws {
        let parsedDisplay = UInt32(displayID)
        let response = try await client.send(
            .applyWallpaper(
                wallpaperDirectoryPath: item.directoryURL.path(percentEncoded: false),
                wallpaperID: item.id,
                displayID: parsedDisplay
            ),
            timeout: 30.0
        )
        try Task.checkCancellation()
        switch response {
        case .ok:
            activeDisplayIDs.insert(displayID)
            if !properties.isEmpty {
                await updateUserProperties(properties, forWallpaper: item.id, onDisplay: displayID)
            }
        case .snapshot(let snap):
            applySnapshot(snap)
            if !properties.isEmpty {
                await updateUserProperties(properties, forWallpaper: item.id, onDisplay: displayID)
            }
        case .cancelled:
            throw CancellationError()
        case .error(let message):
            throw IPCBridgeError(message: message)
        case .pong:
            break
        }
    }

    public func stopWallpaper(onDisplay displayID: String) async {
        activeDisplayIDs.remove(displayID)
        _ = try? await client.send(.stopWallpaper(displayID: UInt32(displayID)), timeout: 5.0)
    }

    public func stopAllWallpapers() async {
        activeDisplayIDs.removeAll()
        _ = try? await client.send(.stopWallpaper(displayID: nil), timeout: 5.0)
    }

    public func updateUserProperties(
        _ properties: [String: UserPropertyValue],
        forWallpaper wallpaperID: String,
        onDisplay displayID: String?
    ) async {
        let parsedDisplay = displayID.flatMap(UInt32.init)
        _ = try? await client.send(
            .updateUserProperties(wallpaperID: wallpaperID, values: properties, displayID: parsedDisplay),
            timeout: 5.0
        )
    }

    public func setPaused(_ paused: Bool) async {
        isPaused = paused
        _ = try? await client.send(.setPaused(paused), timeout: 3.0)
    }

    public func setMuted(_ muted: Bool) async {
        isMuted = muted
        _ = try? await client.send(.setMuted(muted), timeout: 3.0)
    }

    public func applyPowerPolicy(_ policy: PowerPolicy) async {
        currentPowerPolicy = policy
        _ = try? await client.send(.updatePowerPolicy(policy), timeout: 3.0)
    }

    public func sendAssetsPath(_ path: String?) async {
        _ = try? await client.send(.setAssetsPath(path), timeout: 3.0)
    }

    public func sendDisplayMode(_ mode: WallpaperDisplayMode) async {
        let ipcMode: KabeIPCDisplayAssignmentMode
        switch mode {
        case .independent: ipcMode = .independent
        case .mirror: ipcMode = .clone
        case .span: ipcMode = .span
        }
        _ = try? await client.send(.setDisplayAssignmentMode(ipcMode), timeout: 3.0)
    }

    public func currentMetrics() async -> PerformanceMetrics {
        if let snap = await syncSnapshot() {
            return snap.metrics
        }
        return lastMetrics
    }
}
