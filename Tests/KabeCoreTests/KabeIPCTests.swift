import Darwin
import Foundation
import XCTest
@testable import KabeCore

private actor RecordedIPCState {
    var receivedRequests: [KabeIPCRequest] = []
    var activeWallpaperIDs: [UInt32: String] = [:]
    var assignmentMode: KabeIPCDisplayAssignmentMode = .independent
    var powerPolicy: PowerPolicy = .balanced
    var isPaused = false
    var isMuted = false
    var assetsPath: String?
    var userPropertiesByWallpaper: [String: [String: UserPropertyValue]] = [:]
    var openMainWindowCount = 0

    func handle(_ request: KabeIPCRequest) -> KabeIPCResponse {
        receivedRequests.append(request)
        switch request {
        case .ping:
            return .pong(pid: getpid())
        case .getSnapshot:
            return .snapshot(
                KabeIPCWallpaperSnapshot(
                    activeWallpaperIDs: activeWallpaperIDs,
                    displays: [
                        KabeIPCDisplayInfo(
                            id: 1,
                            name: "Built-in Retina Display",
                            width: 3024,
                            height: 1964,
                            scaleFactor: 2.0,
                            isMain: true
                        ),
                        KabeIPCDisplayInfo(
                            id: 2,
                            name: "Studio Display",
                            width: 5120,
                            height: 2880,
                            scaleFactor: 2.0,
                            isMain: false
                        ),
                    ],
                    assignmentMode: assignmentMode,
                    powerPolicy: powerPolicy,
                    isPaused: isPaused,
                    isMuted: isMuted,
                    metrics: RuntimeMetrics(
                        fps: 59.8,
                        frameTimeMsP50: 4.2,
                        frameTimeMsP95: 8.7,
                        cpuUsagePercent: 3.1,
                        memoryMB: 148.5,
                        activePlaybackState: isPaused ? .pausedByUser : .playing
                    ),
                    assetsPath: assetsPath,
                    daemonPID: getpid()
                )
            )
        case .applyWallpaper(_, let wallpaperID, let displayID):
            activeWallpaperIDs[displayID ?? 1] = wallpaperID
            return .ok
        case .stopWallpaper(let displayID):
            if let displayID {
                activeWallpaperIDs.removeValue(forKey: displayID)
            } else {
                activeWallpaperIDs.removeAll()
            }
            return .ok
        case .setDisplayAssignmentMode(let mode):
            assignmentMode = mode
            return .ok
        case .updateUserProperties(let wallpaperID, let values, _):
            userPropertiesByWallpaper[wallpaperID] = values
            return .ok
        case .updatePowerPolicy(let policy):
            powerPolicy = policy
            return .ok
        case .setPaused(let paused):
            isPaused = paused
            return .ok
        case .setMuted(let muted):
            isMuted = muted
            return .ok
        case .setAssetsPath(let path):
            assetsPath = path
            return .ok
        case .openMainWindow:
            openMainWindowCount += 1
            return .ok
        }
    }
}

final class KabeIPCTests: XCTestCase {
    private func makeShortSocketPath(tag: String = "t") -> String {
        let suffix = String(UUID().uuidString.prefix(8))
        return "/tmp/kabe-\(tag)-\(suffix).sock"
    }

    private func cleanupSocket(at path: String) {
        _ = Darwin.unlink(path)
    }

    func testServerStartStopPingPongAndSnapshotRoundTrip() async throws {
        let socketPath = makeShortSocketPath(tag: "snap")
        defer { cleanupSocket(at: socketPath) }

        let state = RecordedIPCState()
        let server = KabeIPCServer(socketPath: socketPath) { request in
            await state.handle(request)
        }
        let client = KabeIPCClient(socketPath: socketPath)

        XCTAssertFalse(server.isRunning)
        XCTAssertFalse(client.isServerReachable())

        try server.start()
        XCTAssertTrue(server.isRunning)
        XCTAssertTrue(client.isServerReachable())

        let pong = try await client.send(.ping)
        XCTAssertEqual(pong, .pong(pid: getpid()))

        let applyResponse = try await client.send(
            .applyWallpaper(
                wallpaperDirectoryPath: "/Users/test/Workshops/123456",
                wallpaperID: "123456",
                displayID: 1
            )
        )
        XCTAssertEqual(applyResponse, .ok)

        let secondApply = try await client.send(
            .applyWallpaper(
                wallpaperDirectoryPath: "/Users/test/Workshops/789012",
                wallpaperID: "789012",
                displayID: 2
            )
        )
        XCTAssertEqual(secondApply, .ok)

        _ = try await client.send(.setDisplayAssignmentMode(.span))
        _ = try await client.send(.setAssetsPath("/Users/test/Steam/assets"))
        _ = try await client.send(.setMuted(true))

        let snapshotResponse = try await client.send(.getSnapshot)
        guard case .snapshot(let snapshot) = snapshotResponse else {
            return XCTFail("Expected .snapshot response, got \(snapshotResponse)")
        }

        XCTAssertEqual(snapshot.activeWallpaperIDs, [1: "123456", 2: "789012"])
        XCTAssertEqual(snapshot.displays.count, 2)
        XCTAssertEqual(snapshot.displays[0].name, "Built-in Retina Display")
        XCTAssertEqual(snapshot.displays[0].isMain, true)
        XCTAssertEqual(snapshot.displays[1].width, 5120)
        XCTAssertEqual(snapshot.assignmentMode, .span)
        XCTAssertEqual(snapshot.powerPolicy, .balanced)
        XCTAssertFalse(snapshot.isPaused)
        XCTAssertTrue(snapshot.isMuted)
        XCTAssertEqual(snapshot.assetsPath, "/Users/test/Steam/assets")
        XCTAssertEqual(snapshot.daemonPID, getpid())
        XCTAssertEqual(snapshot.metrics.fps, 59.8, accuracy: 0.001)
        XCTAssertEqual(snapshot.metrics.activePlaybackState, .playing)

        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        XCTAssertFalse(client.isServerReachable())
    }

    func testCommandDispatchAllControlCenterActions() async throws {
        let socketPath = makeShortSocketPath(tag: "cmd")
        defer { cleanupSocket(at: socketPath) }

        let state = RecordedIPCState()
        let server = KabeIPCServer(socketPath: socketPath) { request in
            await state.handle(request)
        }
        try server.start()
        defer { server.stop() }

        let client = KabeIPCClient(socketPath: socketPath)

        let customPolicy = PowerPolicy(
            targetFPS: 30,
            batteryFPS: 24,
            lowPowerModeAction: .throttleFPS,
            fullscreenAction: .pause,
            occludedDesktopAction: .keepRunning,
            focusedAppAction: .throttleFPS,
            muteWhenOtherAudioPlays: false,
            resolutionScale: 0.75
        )
        let properties: [String: UserPropertyValue] = [
            "enableGlow": .bool(true),
            "bloomIntensity": .number(1.75),
            "tintColor": .color(r: 0.2, g: 0.6, b: 0.9),
            "clockFormat": .string("24h"),
        ]

        let r1 = try await client.send(
            .applyWallpaper(
                wallpaperDirectoryPath: "/tmp/wall-a",
                wallpaperID: "wall-a",
                displayID: 42
            )
        )
        XCTAssertEqual(r1, .ok)
        let r2 = try await client.send(.updatePowerPolicy(customPolicy))
        XCTAssertEqual(r2, .ok)
        let r3 = try await client.send(.setPaused(true))
        XCTAssertEqual(r3, .ok)
        let r4 = try await client.send(.setMuted(true))
        XCTAssertEqual(r4, .ok)
        let r5 = try await client.send(
            .updateUserProperties(
                wallpaperID: "wall-a",
                values: properties,
                displayID: 42
            )
        )
        XCTAssertEqual(r5, .ok)
        let r6 = try await client.send(.setDisplayAssignmentMode(.clone))
        XCTAssertEqual(r6, .ok)
        let r7 = try await client.send(.setAssetsPath(nil))
        XCTAssertEqual(r7, .ok)
        let r8 = try await client.send(.openMainWindow)
        XCTAssertEqual(r8, .ok)

        let storedPolicy = await state.powerPolicy
        let storedPaused = await state.isPaused
        let storedMuted = await state.isMuted
        let storedProps = await state.userPropertiesByWallpaper["wall-a"]
        let storedWallpapers = await state.activeWallpaperIDs
        let openCount = await state.openMainWindowCount

        XCTAssertEqual(storedPolicy, customPolicy)
        XCTAssertTrue(storedPaused)
        XCTAssertTrue(storedMuted)
        XCTAssertEqual(storedProps, properties)
        XCTAssertEqual(storedWallpapers[42], "wall-a")
        XCTAssertEqual(openCount, 1)
    }

    func testConcurrentClientRequests() async throws {
        let socketPath = makeShortSocketPath(tag: "conc")
        defer { cleanupSocket(at: socketPath) }

        let server = KabeIPCServer(socketPath: socketPath) { request in
            switch request {
            case .applyWallpaper(_, let wallpaperID, let displayID):
                try? await Task.sleep(for: .milliseconds(15))
                return .snapshot(
                    KabeIPCWallpaperSnapshot(
                        activeWallpaperIDs: [displayID ?? 0: wallpaperID],
                        daemonPID: getpid()
                    )
                )
            case .ping:
                return .pong(pid: getpid())
            default:
                return .ok
            }
        }
        try server.start()
        defer { server.stop() }

        let client = KabeIPCClient(socketPath: socketPath)
        let requestCount = 12

        let results = try await withThrowingTaskGroup(of: (Int, KabeIPCResponse).self) { group in
            for index in 0..<requestCount {
                group.addTask {
                    let response = try await client.send(
                        .applyWallpaper(
                            wallpaperDirectoryPath: "/tmp/w/\(index)",
                            wallpaperID: "wall-\(index)",
                            displayID: UInt32(index + 1)
                        ),
                        timeout: 5.0
                    )
                    return (index, response)
                }
            }

            var collected: [Int: KabeIPCResponse] = [:]
            for try await (index, response) in group {
                collected[index] = response
            }
            return collected
        }

        XCTAssertEqual(results.count, requestCount)
        for index in 0..<requestCount {
            guard case .snapshot(let snapshot)? = results[index] else {
                XCTFail("Expected snapshot for index \(index), got \(String(describing: results[index]))")
                continue
            }
            XCTAssertEqual(snapshot.activeWallpaperIDs[UInt32(index + 1)], "wall-\(index)")
        }
    }

    func testErrorResponsePropagationAndUnreachableServer() async throws {
        let socketPath = makeShortSocketPath(tag: "err")
        defer { cleanupSocket(at: socketPath) }

        let client = KabeIPCClient(socketPath: socketPath)
        XCTAssertFalse(client.isServerReachable())

        do {
            _ = try await client.send(.ping, timeout: 0.5)
            XCTFail("Expected serverUnavailable error when no server is running")
        } catch let error as KabeIPCError {
            XCTAssertEqual(error, .serverUnavailable(socketPath))
        }

        let server = KabeIPCServer(socketPath: socketPath) { request in
            if case .applyWallpaper(_, let wallpaperID, _) = request {
                return .error("Wallpaper not found: \(wallpaperID)")
            }
            return .ok
        }
        try server.start()
        defer { server.stop() }

        let response = try await client.send(
            .applyWallpaper(
                wallpaperDirectoryPath: "/nonexistent",
                wallpaperID: "missing-999",
                displayID: nil
            )
        )
        XCTAssertEqual(response, .error("Wallpaper not found: missing-999"))
    }

    func testStaleSocketRecovery() async throws {
        let socketPath = makeShortSocketPath(tag: "stale")
        defer { cleanupSocket(at: socketPath) }

        // Create a real unbound/dead Unix domain socket file simulating a crashed daemon.
        let deadFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(deadFD, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() {
                raw[i] = b
            }
        }
        let addrLen = socklen_t((MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2) + bytes.count + 1)
        addr.sun_len = UInt8(addrLen)
        let bindRes: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(deadFD, $0, addrLen)
            }
        }
        XCTAssertEqual(bindRes, 0)
        Darwin.close(deadFD)

        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))
        let client = KabeIPCClient(socketPath: socketPath)
        XCTAssertFalse(client.isServerReachable())

        // A new server should detect the stale socket, unlink it, and bind cleanly.
        let server = KabeIPCServer(socketPath: socketPath) { _ in .pong(pid: getpid()) }
        try server.start()
        defer { server.stop() }

        XCTAssertTrue(client.isServerReachable())
        let response = try await client.send(.ping)
        XCTAssertEqual(response, .pong(pid: getpid()))

        // Starting a second server on the SAME active socket must fail with EADDRINUSE rather than hijacking it.
        let conflictingServer = KabeIPCServer(socketPath: socketPath) { _ in .ok }
        XCTAssertThrowsError(try conflictingServer.start()) { error in
            guard case KabeIPCError.bindFailed(_, let code) = error else {
                return XCTFail("Expected bindFailed, got \(error)")
            }
            XCTAssertEqual(code, EADDRINUSE)
        }
    }

    func testSocketPathTooLongAndMirrorModeDecoding() async throws {
        let longPath = "/tmp/" + String(repeating: "a", count: 140) + ".sock"
        let server = KabeIPCServer(socketPath: longPath) { _ in .ok }
        XCTAssertThrowsError(try server.start()) { error in
            guard case KabeIPCError.socketPathTooLong = error else {
                return XCTFail("Expected socketPathTooLong, got \(error)")
            }
        }

        let mirrorJSON = Data("\"mirror\"".utf8)
        let decoded = try JSONDecoder().decode(KabeIPCDisplayAssignmentMode.self, from: mirrorJSON)
        XCTAssertEqual(decoded, .clone)
    }
}
