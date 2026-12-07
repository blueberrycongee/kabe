import XCTest
import AppKit
import KabeCore
@testable import KabeDesktop

final class DisplayModelTests: XCTestCase {
    func testDisplayNormalizationUsesBottomLeftOrigin() {
        let display = DisplayDescriptor(
            id: DisplayID(2),
            frame: CGRect(x: 100, y: 200, width: 400, height: 300)
        )
        XCTAssertEqual(display.normalizedPoint(forGlobalPoint: CGPoint(x: 300, y: 350)), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(display.normalizedPoint(forGlobalPoint: CGPoint(x: 100, y: 200)), CGPoint(x: 0, y: 0))
        XCTAssertNil(display.normalizedPoint(forGlobalPoint: CGPoint(x: 99, y: 350)))
    }
}

@MainActor
final class DesktopWindowManagerTests: XCTestCase {
    func testWindowsHaveDesktopLevelBehaviorAndAreReclaimedOnDisconnect() {
        let displayA = TestFixtures.display(id: 1, x: 0)
        let displayB = TestFixtures.display(id: 2, x: 1920)
        let manager = DesktopWindowManager(displays: [displayA, displayB], windowLevelOffset: 1, observesScreenParameterChanges: false)
        defer { manager.teardown() }

        XCTAssertEqual(Set(manager.windowsByDisplay.keys), [displayA.id, displayB.id])
        let window = XCTUnwrapAsOptional(manager.window(for: displayA.id))
        XCTAssertEqual(window.frame, displayA.frame)
        XCTAssertEqual(window.level, DesktopWindowManager.desktopWallpaperLevel(offset: 1))
        XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(window.collectionBehavior.contains(.stationary))
        XCTAssertTrue(window.collectionBehavior.contains(.ignoresCycle))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(window.styleMask.contains(.borderless))
        XCTAssertFalse(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .clear)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertFalse(window.hasShadow)

        let movedA = DisplayDescriptor(
            id: displayA.id,
            name: displayA.name,
            frame: CGRect(x: 10, y: 20, width: 1600, height: 900),
            backingScaleFactor: displayA.backingScaleFactor,
            isMain: displayA.isMain,
            refreshRate: displayA.refreshRate
        )
        let result = manager.synchronizeWindows(with: [movedA])
        XCTAssertEqual(result.removedDisplays, [displayB.id])
        XCTAssertEqual(result.updatedDisplays, [displayA.id])
        XCTAssertNil(manager.window(for: displayB.id))
        XCTAssertEqual(manager.window(for: displayA.id)?.frame, movedA.frame)
    }

    func testContentViewInstallation() {
        let display = TestFixtures.display(id: 1, x: 0)
        let manager = DesktopWindowManager(displays: [display], observesScreenParameterChanges: false)
        defer { manager.teardown() }
        let view = NSView(frame: .zero)
        manager.setContentView(view, for: display.id)
        XCTAssertTrue(manager.window(for: display.id)?.contentView === view)
        manager.setContentView(nil, for: display.id)
        XCTAssertNil(manager.window(for: display.id)?.contentView)
    }
}

@MainActor
final class GlobalInputTrackerTests: XCTestCase {
    func testGlobalCoordinatesAreNormalizedPerDisplay() {
        let displayA = TestFixtures.display(id: 1, x: 0, width: 100, height: 100)
        let displayB = TestFixtures.display(id: 2, x: 100, width: 100, height: 100)
        let tracker = GlobalInputTracker(displays: [displayA, displayB])
        var events: [NormalizedPointerEvent] = []
        tracker.onPointerEvent = { event in events.append(event) }

        tracker.processEvent(globalPoint: CGPoint(x: 150, y: 25), kind: .mouseMoved)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].displayID, displayB.id)
        XCTAssertEqual(events[0].normalizedX, 0.5, accuracy: 0.0001)
        XCTAssertEqual(events[0].normalizedY, 0.25, accuracy: 0.0001)
        XCTAssertFalse(events[0].leftDown)

        tracker.processEvent(globalPoint: CGPoint(x: 150, y: 25), kind: .leftMouseDown)
        tracker.processEvent(globalPoint: CGPoint(x: 175, y: 50), kind: .mouseDragged)
        XCTAssertEqual(events.last?.normalizedX ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertTrue(events.last?.leftDown ?? false)

        tracker.processEvent(globalPoint: CGPoint(x: -50, y: 50), kind: .mouseMoved)
        XCTAssertEqual(events.count, 3, "points outside all displays must be ignored")
    }

    func testClickThroughEmptyDesktopVsForegroundAppWindow() {
        let display = TestFixtures.display(id: 1, x: 0, width: 200, height: 100)
        let provider = MutableWindowSnapshotProvider()
        let selfPID = ProcessInfo.processInfo.processIdentifier
        provider.windows = [
            // Non-.regular system window over empty desktop area must NOT block clicks.
            TestFixtures.window(
                owner: "ControlCenter",
                bundleID: "com.apple.controlcenter",
                bounds: CGRect(x: 0, y: 0, width: 100, height: 100),
                isRegularApplication: false,
                ownerPID: 101
            ),
            // Kabe's own window must NOT block clicks.
            TestFixtures.window(
                owner: "Kabe",
                bundleID: "dev.blueberrycongee.kabe",
                bounds: CGRect(x: 0, y: 0, width: 200, height: 100),
                isRegularApplication: true,
                ownerPID: selfPID
            ),
            // Foreground regular app (e.g. Safari) occupies right half x: [100, 200].
            TestFixtures.window(
                owner: "Safari",
                bundleID: "com.apple.Safari",
                bounds: CGRect(x: 100, y: 0, width: 100, height: 100),
                isRegularApplication: true,
                ownerPID: 4242
            )
        ]

        let tracker = GlobalInputTracker(displays: [display], windowSnapshotProvider: provider)
        var events: [NormalizedPointerEvent] = []
        tracker.onPointerEvent = { events.append($0) }

        // 1. Mouse move inside foreground app window STILL updates coordinates for parallax/particles.
        tracker.processEvent(globalPoint: CGPoint(x: 150, y: 50), kind: .mouseMoved)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.last?.kind, .mouseMoved)
        XCTAssertEqual(events.last?.normalizedX ?? -1, 0.75, accuracy: 0.0001)
        XCTAssertFalse(events.last?.leftDown ?? true)

        // 2. Click / right-click / scroll inside foreground app window are downgraded (not misfired).
        tracker.processEvent(globalPoint: CGPoint(x: 150, y: 50), kind: .leftMouseDown)
        XCTAssertEqual(events.last?.kind, .mouseMoved)
        XCTAssertFalse(events.last?.leftDown ?? true)

        tracker.processEvent(globalPoint: CGPoint(x: 150, y: 50), kind: .rightMouseDown)
        XCTAssertEqual(events.last?.kind, .mouseMoved)
        XCTAssertFalse(events.last?.leftDown ?? true)

        tracker.processEvent(globalPoint: CGPoint(x: 150, y: 50), kind: .scrollWheel, scrollDeltaX: 4, scrollDeltaY: -10)
        XCTAssertEqual(events.last?.kind, .mouseMoved)
        XCTAssertEqual(events.last?.scrollDeltaX, 0)
        XCTAssertEqual(events.last?.scrollDeltaY, 0)

        // 3. Click / scroll on empty desktop (left half x: 50) passes through despite system UI & Kabe overlap.
        tracker.processEvent(globalPoint: CGPoint(x: 50, y: 50), kind: .leftMouseDown)
        XCTAssertEqual(events.last?.kind, .leftMouseDown)
        XCTAssertTrue(events.last?.leftDown ?? false)
        XCTAssertEqual(events.last?.normalizedX ?? -1, 0.25, accuracy: 0.0001)

        // 4. Drag into foreground window and release there MUST deliver leftMouseUp so button state never sticks.
        tracker.processEvent(globalPoint: CGPoint(x: 140, y: 60), kind: .mouseDragged)
        XCTAssertEqual(events.last?.kind, .mouseDragged)
        XCTAssertTrue(events.last?.leftDown ?? false)

        tracker.processEvent(globalPoint: CGPoint(x: 160, y: 70), kind: .leftMouseUp)
        XCTAssertEqual(events.last?.kind, .leftMouseUp)
        XCTAssertFalse(events.last?.leftDown ?? true)

        // 5. After release, a new click inside Safari is blocked again, while scroll on desktop works.
        tracker.processEvent(globalPoint: CGPoint(x: 160, y: 70), kind: .leftMouseDown)
        XCTAssertEqual(events.last?.kind, .mouseMoved)
        XCTAssertFalse(events.last?.leftDown ?? true)

        tracker.processEvent(globalPoint: CGPoint(x: 40, y: 30), kind: .scrollWheel, scrollDeltaX: 2, scrollDeltaY: -6)
        XCTAssertEqual(events.last?.kind, .scrollWheel)
        XCTAssertEqual(events.last?.scrollDeltaX, 2)
        XCTAssertEqual(events.last?.scrollDeltaY, -6)
    }

    func testRapidMouseMovesAreCoalescedWhileClicksAndScrollStayImmediate() async {
        let display = TestFixtures.display(id: 1, x: 0, width: 200, height: 100)
        let tracker = GlobalInputTracker(displays: [display], maxMoveRateHz: 30)
        tracker.moveDeadzonePoints = 0
        var events: [NormalizedPointerEvent] = []
        tracker.onPointerEvent = { events.append($0) }

        tracker.processEvent(globalPoint: CGPoint(x: 1, y: 50), kind: .mouseMoved)
        XCTAssertEqual(events.count, 1)
        for index in 2...40 {
            tracker.processEvent(globalPoint: CGPoint(x: CGFloat(index), y: 50), kind: .mouseMoved)
        }
        XCTAssertEqual(events.count, 1, "a same-runloop high-frequency move burst must not reach the renderer")

        tracker.processEvent(globalPoint: CGPoint(x: 100, y: 50), kind: .leftMouseDown)
        tracker.processEvent(globalPoint: CGPoint(x: 100, y: 50), kind: .leftMouseUp)
        tracker.processEvent(globalPoint: CGPoint(x: 100, y: 50), kind: .scrollWheel, scrollDeltaY: -4)
        XCTAssertEqual(events.dropFirst().map(\.kind), [.leftMouseDown, .leftMouseUp, .scrollWheel])
        XCTAssertEqual(events.last?.scrollDeltaY, -4)

        tracker.processEvent(globalPoint: CGPoint(x: 20, y: 50), kind: .mouseMoved)
        for index in 21...30 {
            tracker.processEvent(globalPoint: CGPoint(x: CGFloat(index), y: 50), kind: .mouseMoved)
        }
        let countBeforeFlush = events.count
        var flushed = false
        for _ in 0..<100 {
            if events.count > countBeforeFlush {
                flushed = true
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(flushed, "the latest coalesced mouse position must be delivered on the trailing edge")
        XCTAssertEqual(events.last?.globalX, 30)
    }
}


@MainActor
final class VideoDesktopRendererTests: XCTestCase {
    func testMetalPipelineCompilesAndPauseStopsDisplayLink() {
        let renderer = VideoDesktopRenderer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        defer { renderer.teardown() }
        XCTAssertNil(renderer.shaderCompilationError)
        renderer.setTargetFPS(24)
        renderer.setPaused(true)
        XCTAssertTrue(renderer.isPaused)
        renderer.setPaused(false)
        XCTAssertFalse(renderer.isPaused)
    }
}

final class TelemetryCollectorTests: XCTestCase {
    func testSlidingWindowFPSPercentilesAndMachMemory() {
        let collector = TelemetryCollector(windowDuration: 5, now: { 4 })
        collector.setPlaybackState(.playing)
        for index in 0..<4 {
            collector.recordFrame(durationMilliseconds: 10, timestamp: TimeInterval(index))
        }
        collector.recordFrame(durationMilliseconds: 100, timestamp: 4)

        let metrics = collector.metrics()
        XCTAssertEqual(metrics.fps, 1.0, accuracy: 0.0001)
        XCTAssertEqual(metrics.frameTimeMsP50, 10, accuracy: 0.0001)
        XCTAssertEqual(metrics.frameTimeMsP95, 100, accuracy: 0.0001)
        XCTAssertGreaterThan(metrics.memoryMB, 0)
        XCTAssertGreaterThanOrEqual(metrics.cpuUsagePercent, 0)
        XCTAssertEqual(metrics.activePlaybackState, .playing)
    }

    func testSlidingWindowDropsOldSamples() {
        let collector = TelemetryCollector(windowDuration: 2, now: { 3 })
        collector.setPlaybackState(.playing)
        for index in 0...3 {
            collector.recordFrame(durationMilliseconds: 16, timestamp: TimeInterval(index))
        }
        let metrics = collector.metrics()
        XCTAssertEqual(metrics.fps, 1.0, accuracy: 0.0001)
    }
}

enum TestFixtures {
    static func display(
        id: UInt32,
        x: CGFloat,
        y: CGFloat = 0,
        width: CGFloat = 1920,
        height: CGFloat = 1080
    ) -> DisplayDescriptor {
        DisplayDescriptor(
            id: DisplayID(id),
            name: "Display \(id)",
            frame: CGRect(x: x, y: y, width: width, height: height),
            backingScaleFactor: 2,
            isMain: id == 1,
            refreshRate: 60
        )
    }

    static func window(
        owner: String,
        bundleID: String? = nil,
        bounds: CGRect,
        layer: Int = 0,
        alpha: Double = 1,
        isRegularApplication: Bool = true,
        ownerPID: pid_t = 999
    ) -> WindowSnapshot {
        WindowSnapshot(
            ownerName: owner,
            bundleIdentifier: bundleID,
            ownerPID: ownerPID,
            bounds: bounds,
            layer: layer,
            alpha: alpha,
            isRegularApplication: isRegularApplication
        )
    }
}

private func XCTUnwrapAsOptional<T>(_ value: T?) -> T {
    guard let value else {
        XCTFail("Expected non-nil value")
        fatalError("Expected non-nil value")
    }
    return value
}
