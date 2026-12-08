import XCTest
import WebKit
import KabeCore
@testable import KabeWeb

final class KabeLocalSchemeHandlerTests: XCTestCase {
    func testMIMETypeMappingCoversWebWallpaperAssets() {
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "index.html"), "text/html")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "app.mjs"), "text/javascript")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "style.css"), "text/css")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "module.wasm"), "application/wasm")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "project.json"), "application/json")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "icon.svg"), "image/svg+xml")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "image.webp"), "image/webp")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "movie.webm"), "video/webm")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "sound.ogg"), "audio/ogg")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "font.woff2"), "font/woff2")
        XCTAssertEqual(KabeLocalSchemeHandler.mimeType(forPath: "asset.unknown"), "application/octet-stream")
    }

    func testStrictPathNormalizationRejectsTraversal() {
        XCTAssertEqual(KabeLocalSchemeHandler.normalizedResourcePath("/js/app.js"), "js/app.js")
        XCTAssertEqual(KabeLocalSchemeHandler.normalizedResourcePath(""), "index.html")
        XCTAssertNil(KabeLocalSchemeHandler.normalizedResourcePath("../secret"))
        XCTAssertNil(KabeLocalSchemeHandler.normalizedResourcePath("assets/../../secret"))
        XCTAssertNil(KabeLocalSchemeHandler.normalizedResourcePath("..\\secret"))
    }

    func testRangeParsing() {
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader(nil, contentLength: 10), .satisfiable(0..<10))
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=2-5", contentLength: 10), .satisfiable(2..<6))
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=8-", contentLength: 10), .satisfiable(8..<10))
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=-4", contentLength: 10), .satisfiable(6..<10))
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=-99", contentLength: 10), .satisfiable(0..<10))
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=2-99", contentLength: 10), .satisfiable(2..<10))
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=10-11", contentLength: 10), .invalid)
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=4-2", contentLength: 10), .invalid)
        XCTAssertEqual(KabeLocalSchemeHandler.parseRangeHeader("bytes=0-1,3-4", contentLength: 10), .invalid)
    }

    @MainActor
    func testSchemeHandlerServesFullResource() {
        let bytes = Data("hello kabe".utf8)
        let handler = KabeLocalSchemeHandler(vfs: CompositeVFS(mounts: [
            MemoryVFSMount(files: ["index.html": bytes])
        ]))
        let task = MockURLSchemeTask(url: URL(string: "kabe-local://wallpaper/index.html")!)
        handler.webView(WKWebView(), start: task)

        XCTAssertTrue(task.didFinishCalled)
        XCTAssertEqual(task.receivedData, bytes)
        let response = task.responses.first as? HTTPURLResponse
        XCTAssertEqual(response?.statusCode, 200)
        XCTAssertEqual(response?.allHeaderFields["Content-Type"] as? String, "text/html")
        XCTAssertEqual(response?.allHeaderFields["Accept-Ranges"] as? String, "bytes")
    }

    @MainActor
    func testSchemeHandlerServesRangeResponse() {
        let bytes = Data("0123456789".utf8)
        let handler = KabeLocalSchemeHandler(vfs: CompositeVFS(mounts: [
            MemoryVFSMount(files: ["video.mp4": bytes])
        ]))
        var request = URLRequest(url: URL(string: "kabe-local://wallpaper/video.mp4")!)
        request.setValue("bytes=2-5", forHTTPHeaderField: "Range")
        let task = MockURLSchemeTask(request: request)
        handler.webView(WKWebView(), start: task)

        XCTAssertEqual(task.receivedData, Data("2345".utf8))
        let response = task.responses.first as? HTTPURLResponse
        XCTAssertEqual(response?.statusCode, 206)
        XCTAssertEqual(response?.allHeaderFields["Content-Range"] as? String, "bytes 2-5/10")
    }

    @MainActor
    func testSchemeHandlerRejectsTraversalAndInvalidRange() {
        let handler = KabeLocalSchemeHandler(vfs: CompositeVFS(mounts: [
            MemoryVFSMount(files: ["index.html": Data("ok".utf8)])
        ]))

        let traversal = MockURLSchemeTask(url: URL(string: "kabe-local://wallpaper/../secret")!)
        handler.webView(WKWebView(), start: traversal)
        XCTAssertEqual((traversal.responses.first as? HTTPURLResponse)?.statusCode, 403)

        var request = URLRequest(url: URL(string: "kabe-local://wallpaper/index.html")!)
        request.setValue("bytes=99-100", forHTTPHeaderField: "Range")
        let invalidRange = MockURLSchemeTask(request: request)
        handler.webView(WKWebView(), start: invalidRange)
        XCTAssertEqual((invalidRange.responses.first as? HTTPURLResponse)?.statusCode, 416)
    }
}

final class WebWallpaperBridgeTests: XCTestCase {
    func testGeneratedJavaScriptExposesWallpaperEngineCompatibilityAPIs() {
        let bridge = WebWallpaperBridge()
        for expected in [
            "wallpaperPropertyListener",
            "applyUserProperties",
            "applyGeneralProperties",
            "setPaused",
            "wallpaperRegisterAudioListener",
            "wallpaperRegisterMediaStatusListener",
            "wallpaperRegisterMediaPropertiesListener",
            "wallpaperRegisterMediaThumbnailListener",
            "wallpaperRegisterMediaTimelineListener",
            "dispatchPointerEvent",
            "requestAnimationFrame",
        ] {
            XCTAssertTrue(bridge.javaScriptSource.contains(expected), "missing \(expected)")
        }
    }

    func testUserPropertiesAreWrappedAndColorsUseWPEStringFormat() throws {
        let json = try WebWallpaperBridge.wrappedPropertiesJSON([
            "speed": .number(0.75),
            "enabled": .bool(true),
            "tint": .color(r: 0.25, g: 0.5, b: 1),
            "label": .string("hello"),
        ])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]])
        XCTAssertEqual(object["speed"]?["value"] as? Double, 0.75)
        XCTAssertEqual(object["enabled"]?["value"] as? Bool, true)
        XCTAssertEqual(object["tint"]?["value"] as? String, "0.25 0.5 1")
        XCTAssertEqual(object["label"]?["value"] as? String, "hello")
    }

    func testBridgeScriptGeneration() throws {
        let userScript = try WebWallpaperBridge.applyUserPropertiesScript(["fps": .number(60)])
        XCTAssertTrue(userScript.contains("applyUserProperties"))
        XCTAssertTrue(userScript.contains("\"value\":60"))

        let general = try WebWallpaperBridge.applyGeneralPropertiesScript(fps: 24)
        XCTAssertTrue(general.contains("applyGeneralProperties"))
        XCTAssertTrue(general.contains("\"fps\":24"))

        XCTAssertTrue(WebWallpaperBridge.setPausedScript(true).contains("setPaused(true)"))
        let spectrum = WebWallpaperBridge.audioSpectrumScript(Array(repeating: 0.5, count: 128))
        XCTAssertTrue(spectrum.contains("dispatchAudioSpectrum"))
        XCTAssertTrue(spectrum.contains("0.5"))
    }
}

@MainActor
final class WebWallpaperEngineIntegrationTests: XCTestCase {
    func testRealWebViewReceivesPropertiesPauseAudioAndPointerEvents() async throws {
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script>
        window.receivedUser = null;
        window.receivedGeneral = null;
        window.pausedValue = null;
        window.audioLengths = [];
        window.pointerLog = [];
        window.mediaStatus = null;
        window.wallpaperPropertyListener = {
            applyUserProperties: function(properties) { window.receivedUser = properties; },
            applyGeneralProperties: function(properties) { window.receivedGeneral = properties; },
            setPaused: function(paused) { window.pausedValue = paused; }
        };
        window.wallpaperRegisterAudioListener(function(spectrum) { window.audioLengths.push(spectrum.length); });
        window.wallpaperRegisterMediaStatusListener(function(status) { window.mediaStatus = status; });
        document.addEventListener('mousemove', function(event) { window.pointerLog.push('move:' + event.clientX + ':' + event.clientY); });
        document.addEventListener('mousedown', function(event) { window.pointerLog.push('down:' + event.clientX + ':' + event.clientY); });
        document.addEventListener('mouseup', function(event) { window.pointerLog.push('up:' + event.clientX + ':' + event.clientY); });
        document.addEventListener('wheel', function(event) { window.pointerLog.push('wheel:' + event.deltaX + ':' + event.deltaY); });
        </script>
        </body></html>
        """
        let vfs = CompositeVFS(mounts: [MemoryVFSMount(files: ["index.html": Data(html.utf8)])])
        let engine = WebWallpaperEngine(frame: CGRect(x: 0, y: 0, width: 800, height: 600), vfs: vfs)
        defer { engine.teardown() }

        _ = try await engine.loadAndWait(timeout: 10)
        try engine.updateUserProperties([
            "speed": .number(0.75),
            "tint": .color(r: 0.25, g: 0.5, b: 1),
        ])
        try await waitForJavaScriptTrue(
            engine: engine,
            expression: "window.receivedUser && window.receivedUser.speed.value === 0.75 && window.receivedUser.tint.value === '0.25 0.5 1'"
        )

        try engine.applyGeneralProperties(fps: 24)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.receivedGeneral && window.receivedGeneral.fps === 24")

        engine.pushAudioSpectrum(Array(repeating: 0.5, count: 128), timestamp: 0)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.audioLengths.length === 1 && window.audioLengths[0] === 128")
        engine.pushAudioSpectrum(Array(repeating: 0.6, count: 128), timestamp: 0.01)
        try await Task.sleep(nanoseconds: 100_000_000)
        let throttledAudioCount = try await engine.webView.evaluateJavaScript("window.audioLengths.length") as? Int
        XCTAssertEqual(throttledAudioCount, 1)
        engine.pushAudioSpectrum(Array(repeating: 0.7, count: 128), timestamp: 0.04)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.audioLengths.length === 2")

        engine.setPaused(true)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.pausedValue === true")
        engine.pushAudioSpectrum(Array(repeating: 0.8, count: 128), timestamp: 1)
        try await Task.sleep(nanoseconds: 150_000_000)
        let audioCountAfterPause = try await engine.webView.evaluateJavaScript("window.audioLengths.length") as? Int
        XCTAssertEqual(audioCountAfterPause, 2)

        engine.setPaused(false)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.pausedValue === false")
        engine.updatePointer(normalized: CGPoint(x: 0.5, y: 0.5), leftDown: false)
        engine.updatePointer(normalized: CGPoint(x: 0.5, y: 0.5), leftDown: true)
        engine.updatePointer(normalized: CGPoint(x: 0.5, y: 0.5), leftDown: false)
        try await waitForJavaScriptTrue(
            engine: engine,
            expression: "window.pointerLog.some(function(x){return x.indexOf('move:')===0}) && window.pointerLog.some(function(x){return x.indexOf('down:')===0}) && window.pointerLog.some(function(x){return x.indexOf('up:')===0})"
        )
        let centerEvent = try await engine.webView.evaluateJavaScript("window.pointerLog.filter(function(x){return x.indexOf('move:')===0})[0]") as? String
        XCTAssertEqual(centerEvent, "move:400:300")

        engine.sendWheelEvent(normalized: CGPoint(x: 0.5, y: 0.5), deltaX: 3, deltaY: -12)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.pointerLog.indexOf('wheel:3:-12') >= 0")

        let mediaScript = WebWallpaperBridge.mediaListenerScript(kind: .status, payloadJSON: "{\"playing\":true}")
        engine.evaluate(mediaScript)
        try await waitForJavaScriptTrue(engine: engine, expression: "window.mediaStatus && window.mediaStatus.playing === true")
    }

    func testPropertiesDeliveredBeforeLoadFinishAreReplayedAfterNavigationCompletes() async throws {
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script>
        window.appliedUser = null;
        window.appliedGeneral = null;
        window.wallpaperPropertyListener = {
            applyUserProperties: function(properties) { window.appliedUser = properties; },
            applyGeneralProperties: function(properties) { window.appliedGeneral = properties; }
        };
        </script>
        </body></html>
        """
        let vfs = CompositeVFS(mounts: [MemoryVFSMount(files: ["index.html": Data(html.utf8)])])
        let engine = WebWallpaperEngine(frame: CGRect(x: 0, y: 0, width: 640, height: 360), vfs: vfs)
        defer { engine.teardown() }

        // Simulate DesktopWallpaperCoordinator.install calling updateUserProperties & applyGeneralProperties
        // synchronously before WKWebView finishes loading kabe-local://wallpaper/index.html.
        _ = try engine.load()
        try engine.updateUserProperties(["clock_enable": .bool(true), "speed": .number(1.5)])
        try engine.applyGeneralProperties(fps: 30)

        try await engine.waitForLoad(timeout: 10)
        try await waitForJavaScriptTrue(
            engine: engine,
            expression: "window.appliedUser && window.appliedUser.clock_enable.value === true && window.appliedUser.speed.value === 1.5 && window.appliedGeneral && window.appliedGeneral.fps === 30"
        )
    }

    func testRealWorkshopModuleVisualizerInitializesWithoutErrorsWhenEnabled() async throws {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kabe/Workshops/1081733658", isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("project.json").path) else {
            throw XCTSkip("Workshop 1081733658 not present locally")
        }
        let project = try WallpaperProject(contentsOf: dir.appendingPathComponent("project.json"))
        let propertySet = UserPropertySet(project: project)
        XCTAssertTrue(propertySet.visibleKeys.contains("clock_enable"), "Top-level module toggles must be visible")
        XCTAssertTrue(propertySet.visibleKeys.contains("visual_bar_enabled"), "Top-level visualizer toggle must be visible")

        let engine = try WebWallpaperEngine(frame: CGRect(x: 0, y: 0, width: 1280, height: 720), directoryURL: dir)
        defer { engine.teardown() }

        var props = propertySet.effectiveValues
        props["clock_enable"] = .bool(true)
        props["visual_bar_enabled"] = .bool(true)

        _ = try engine.loadWallpaper(project: project)
        try engine.updateUserProperties(props)
        try engine.applyGeneralProperties(fps: 30)
        try await engine.waitForLoad(timeout: 10)

        try await waitForJavaScriptTrue(
            engine: engine,
            expression: "document.getElementById('warning') === null && document.body.style.backgroundColor === 'black' && Number.isFinite(createjs.Ticker.getFPS()) && Math.round(createjs.Ticker.getFPS()) === 30 && !!WALLPAPER.clock_digital && !!WALLPAPER.visual_bar"
        )
    }

    private func waitForJavaScriptTrue(engine: WebWallpaperEngine, expression: String) async throws {
        for _ in 0..<100 {
            let value = try await engine.webView.evaluateJavaScript(expression)
            if (value as? Bool) == true || (value as? NSNumber)?.boolValue == true {
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out waiting for JavaScript expression: \(expression)")
    }
}

private final class MockURLSchemeTask: NSObject, WKURLSchemeTask {
    var request: URLRequest
    private(set) var responses: [URLResponse] = []
    private(set) var receivedData = Data()
    private(set) var didFinishCalled = false
    private(set) var errors: [any Error] = []

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    init(request: URLRequest) {
        self.request = request
    }

    func didReceive(_ response: URLResponse) {
        responses.append(response)
    }

    func didReceive(_ data: Data) {
        receivedData.append(data)
    }

    func didFinish() {
        didFinishCalled = true
    }

    func didFailWithError(_ error: any Error) {
        errors.append(error)
    }
}
