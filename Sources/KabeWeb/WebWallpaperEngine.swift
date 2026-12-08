import Foundation
import KabeCore
import QuartzCore
import WebKit

public enum WebWallpaperLoadingState: Sendable, Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
}

/// Main-actor owner of a transparent, borderless `WKWebView` configured for Wallpaper Engine
/// web wallpapers. The engine is intentionally explicit about teardown: stopping input, audio
/// pushes, scripts, and loading is what keeps paused/unloaded wallpapers at effectively zero cost.
@MainActor
public final class WebWallpaperEngine: NSObject {
    public let bridge: WebWallpaperBridge
    public let schemeHandler: KabeLocalSchemeHandler
    public let webView: WKWebView

    public private(set) var loadingState: WebWallpaperLoadingState = .idle
    public private(set) var currentResourcePath: String?
    public private(set) var isPaused = false
    public private(set) var isMuted = false
    public private(set) var isTornDown = false

    /// Maximum number of audio spectrum evaluations per second. Set to 0 to disable throttling.
    public var audioSpectrumFrameRateLimit: Int = 30
    /// Maximum number of mousemove DOM dispatches per second. Set to 0 to disable throttling.
    public var pointerFrameRateLimit: Int = 30

    private var lastAudioPushTimestamp: TimeInterval?
    private var lastAudioWasSilent = false
    private var lastPointerPushTimestamp: TimeInterval?
    private var lastPointerPoint: CGPoint?
    private var pointerLeftDown = false

    private var storedUserProperties: [String: UserPropertyValue] = [:]
    private var hasStoredUserProperties = false
    private var storedGeneralFPS: Int?
    private var storedGeneralProperties: [String: UserPropertyValue] = [:]
    private var hasStoredGeneralProperties = false
    private var telemetryHandler: WeakScriptMessageHandler?

    public var onFramesRendered: (@MainActor (Int, Double) -> Void)?

    public private(set) var audioPushCountForTesting: Int = 0
    public private(set) var pointerMovePushCountForTesting: Int = 0

    public init(
        frame: CGRect = .zero,
        vfs: any VirtualFileSystem,
        bridge: WebWallpaperBridge = WebWallpaperBridge(),
        configuration: WKWebViewConfiguration? = nil
    ) {
        self.bridge = bridge
        self.schemeHandler = KabeLocalSchemeHandler(vfs: vfs)
        let configuration = configuration ?? WKWebViewConfiguration()
        self.webView = Self.makeWebView(frame: frame, configuration: configuration, schemeHandler: schemeHandler, bridge: bridge)
        super.init()
        installTelemetryHandler()
        webView.navigationDelegate = self
    }

    public convenience init(
        frame: CGRect = .zero,
        directoryURL: URL,
        bridge: WebWallpaperBridge = WebWallpaperBridge(),
        configuration: WKWebViewConfiguration? = nil
    ) throws {
        self.init(
            frame: frame,
            schemeHandler: try KabeLocalSchemeHandler(directoryURL: directoryURL),
            bridge: bridge,
            configuration: configuration
        )
    }

    public init(
        frame: CGRect = .zero,
        schemeHandler: KabeLocalSchemeHandler,
        bridge: WebWallpaperBridge = WebWallpaperBridge(),
        configuration: WKWebViewConfiguration? = nil
    ) {
        self.bridge = bridge
        self.schemeHandler = schemeHandler
        let configuration = configuration ?? WKWebViewConfiguration()
        self.webView = Self.makeWebView(frame: frame, configuration: configuration, schemeHandler: schemeHandler, bridge: bridge)
        super.init()
        installTelemetryHandler()
        webView.navigationDelegate = self
    }

    private func installTelemetryHandler() {
        let handler = WeakScriptMessageHandler(target: self)
        telemetryHandler = handler
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "kabeTelemetry")
        webView.configuration.userContentController.add(handler, name: "kabeTelemetry")
    }

    private static func makeWebView(
        frame: CGRect,
        configuration: WKWebViewConfiguration,
        schemeHandler: KabeLocalSchemeHandler,
        bridge: WebWallpaperBridge
    ) -> WKWebView {
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: KabeLocalSchemeHandler.scheme)
        configuration.userContentController.addUserScript(bridge.makeUserScript())
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let webView = WKWebView(frame: frame, configuration: configuration)
        // `drawsBackground` is still the effective WebKit transparency switch on macOS, but is
        // no longer exposed in the Swift SDK overlay; use key-value coding for the documented legacy key.
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.black.cgColor
        webView.layer?.isOpaque = true
        return webView
    }

    /// Loads a resource relative to the wallpaper root, defaulting an empty path to `index.html`.
    @discardableResult
    public func load(filePath rawPath: String = KabeLocalSchemeHandler.defaultEntryFile) throws -> URL {
        guard !isTornDown else { throw KabeError.invalidFormat("Web wallpaper engine has been torn down") }
        guard let normalized = KabeLocalSchemeHandler.normalizedResourcePath(rawPath) else {
            throw KabeError.invalidFormat("Unsafe web wallpaper path: \(rawPath)")
        }
        guard schemeHandler.containsResource(normalized) else {
            throw KabeError.fileNotFound(normalized)
        }
        guard let url = KabeLocalSchemeHandler.url(forResourcePath: normalized) else {
            throw KabeError.invalidFormat("Unable to construct kabe-local URL for \(normalized)")
        }
        currentResourcePath = normalized
        loadingState = .loading
        webView.load(URLRequest(url: url))
        return url
    }

    /// Loads `project.file`, or `index.html` when the project does not declare a file.
    @discardableResult
    public func loadWallpaper(project: WallpaperProject) throws -> URL {
        let file = project.file.trimmingCharacters(in: .whitespacesAndNewlines)
        return try load(filePath: file.isEmpty ? KabeLocalSchemeHandler.defaultEntryFile : file)
    }

    /// Loads and suspends until WebKit reports success/failure. Useful for tests and controlled
    /// hot-swapping; normal desktop use can simply call `load(filePath:)`.
    @discardableResult
    public func loadAndWait(filePath: String = KabeLocalSchemeHandler.defaultEntryFile, timeout: TimeInterval = 10) async throws -> URL {
        let url = try load(filePath: filePath)
        try await waitForLoad(timeout: timeout)
        return url
    }

    public func waitForLoad(timeout: TimeInterval = 10) async throws {
        let deadline = CACurrentMediaTime() + timeout
        while CACurrentMediaTime() < deadline {
            switch loadingState {
            case .loaded: return
            case .failed(let message): throw KabeError.ioError(message)
            case .idle, .loading: break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw KabeError.ioError("Timed out waiting for web wallpaper to load")
    }

    public func reload() {
        guard !isTornDown else { return }
        loadingState = .loading
        webView.reload()
    }

    public func updateUserProperties(_ properties: [String: UserPropertyValue]) throws {
        guard !isTornDown else { return }
        storedUserProperties.merge(properties) { _, new in new }
        hasStoredUserProperties = true
        if loadingState == .loaded {
            evaluate(try WebWallpaperBridge.applyUserPropertiesScript(properties))
        }
    }

    public func applyGeneralProperties(fps: Int? = nil, properties: [String: UserPropertyValue] = [:]) throws {
        guard !isTornDown else { return }
        if let fps { storedGeneralFPS = fps }
        storedGeneralProperties.merge(properties) { _, new in new }
        hasStoredGeneralProperties = true
        if loadingState == .loaded {
            evaluate(try WebWallpaperBridge.applyGeneralPropertiesScript(fps: fps, properties: properties))
        }
    }

    /// Pushes Wallpaper Engine's 128-bin format: left 64 followed by right 64.
    /// No JavaScript is evaluated while paused, so audio visualization does not keep a paused page awake.
    /// Consecutive silent frames are skipped after sending one zero-spectrum frame so visualizers settle at 0% IPC cost.
    public func pushAudioSpectrum(_ spectrum128: [Float], timestamp: TimeInterval = CACurrentMediaTime()) {
        guard !isPaused, !isTornDown else { return }
        let isSilent = spectrum128.prefix(128).allSatisfy { !$0.isFinite || abs($0) < 1e-4 }
        if isSilent && lastAudioWasSilent { return }
        if audioSpectrumFrameRateLimit > 0, let lastAudioPushTimestamp {
            let minimumInterval = 1.0 / Double(max(1, audioSpectrumFrameRateLimit))
            guard timestamp - lastAudioPushTimestamp >= minimumInterval else { return }
        }
        lastAudioPushTimestamp = timestamp
        lastAudioWasSilent = isSilent
        audioPushCountForTesting += 1
        evaluate(WebWallpaperBridge.audioSpectrumScript(spectrum128))
    }

    public func pushAudioSpectrum(_ snapshot: AudioSpectrumSnapshot, timestamp: TimeInterval = CACurrentMediaTime()) {
        pushAudioSpectrum(snapshot.left64 + snapshot.right64, timestamp: timestamp)
    }

    /// Updates pointer state and synthesizes DOM events. `normalized` uses bottom-left-origin
    /// display coordinates; the JavaScript bridge converts them into top-left DOM coordinates.
    public func updatePointer(normalized: CGPoint, leftDown: Bool, timestamp: TimeInterval = CACurrentMediaTime()) {
        guard !isPaused, !isTornDown else { return }
        let point = CGPoint(
            x: min(1, max(0, normalized.x)),
            y: min(1, max(0, normalized.y))
        )
        let buttonChanged = leftDown != pointerLeftDown
        defer {
            pointerLeftDown = leftDown
        }

        let movedSignificantly: Bool
        if let last = lastPointerPoint {
            movedSignificantly = abs(point.x - last.x) >= 0.0005 || abs(point.y - last.y) >= 0.0005
        } else {
            movedSignificantly = true
        }
        let withinRateLimit: Bool
        if pointerFrameRateLimit > 0, let lastTimestamp = lastPointerPushTimestamp {
            withinRateLimit = (timestamp - lastTimestamp) >= (1.0 / Double(max(1, pointerFrameRateLimit)))
        } else {
            withinRateLimit = true
        }

        if buttonChanged || (movedSignificantly && withinRateLimit) {
            lastPointerPoint = point
            lastPointerPushTimestamp = timestamp
            pointerMovePushCountForTesting += 1
            evaluate(WebWallpaperBridge.pointerEventScript(kind: .mousemove, normalizedX: point.x, normalizedY: point.y, leftDown: leftDown))
        }
        if buttonChanged {
            evaluate(WebWallpaperBridge.pointerEventScript(
                kind: leftDown ? .mousedown : .mouseup,
                normalizedX: point.x,
                normalizedY: point.y,
                leftDown: leftDown
            ))
        }
    }

    public func sendWheelEvent(normalized: CGPoint, deltaX: Double, deltaY: Double) {
        guard !isPaused, !isTornDown else { return }
        evaluate(WebWallpaperBridge.pointerEventScript(
            kind: .wheel,
            normalizedX: normalized.x,
            normalizedY: normalized.y,
            leftDown: pointerLeftDown,
            wheelDeltaX: deltaX,
            wheelDeltaY: deltaY
        ))
    }

    public func setPaused(_ paused: Bool) {
        guard !isTornDown, isPaused != paused else { return }
        isPaused = paused
        if paused {
            lastAudioPushTimestamp = nil
            webView.pauseAllMediaPlayback()
        }
        if loadingState == .loaded {
            evaluate(WebWallpaperBridge.setPausedScript(paused))
        }
    }

    public func setMuted(_ muted: Bool) {
        guard !isTornDown else { return }
        isMuted = muted
        if loadingState == .loaded {
            evaluate(WebWallpaperBridge.setMutedScript(muted))
        }
    }

    /// Evaluates a script and intentionally ignores ordinary cancellation errors. Bridge errors
    /// are isolated inside JavaScript by the dispatcher so one wallpaper cannot crash the engine.
    public func evaluate(_ javaScript: String, completion: (@MainActor (Result<Any?, any Error>) -> Void)? = nil) {
        guard !isTornDown else { return }
        webView.evaluateJavaScript(javaScript) { value, error in
            if let completion {
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(value))
                }
            }
        }
    }

    /// Detaches the web view and releases page resources. The instance is deliberately not
    /// reusable after teardown because WKWebView does not support replacing its scheme handlers.
    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "kabeTelemetry")
        webView.configuration.userContentController.removeAllUserScripts()
        telemetryHandler = nil
        onFramesRendered = nil
        webView.removeFromSuperview()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func replayStateAfterLoad() {
        guard !isTornDown else { return }
        if hasStoredUserProperties, let script = try? WebWallpaperBridge.applyUserPropertiesScript(storedUserProperties) {
            evaluate(script)
        }
        if hasStoredGeneralProperties,
           let script = try? WebWallpaperBridge.applyGeneralPropertiesScript(fps: storedGeneralFPS, properties: storedGeneralProperties) {
            evaluate(script)
        }
        if isMuted {
            evaluate(WebWallpaperBridge.setMutedScript(true))
        }
        evaluate(WebWallpaperBridge.setPausedScript(isPaused))
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebWallpaperEngine?

    init(target: WebWallpaperEngine) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "kabeTelemetry",
              let dict = message.body as? [String: Any],
              let frames = dict["frames"] as? NSNumber,
              let elapsedMs = dict["elapsedMs"] as? NSNumber,
              frames.intValue > 0, elapsedMs.doubleValue > 0 else {
            return
        }
        target?.onFramesRendered?(frames.intValue, elapsedMs.doubleValue)
    }
}

extension WebWallpaperEngine: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadingState = .loaded
        replayStateAfterLoad()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loadingState = .failed(error.localizedDescription)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loadingState = .failed(error.localizedDescription)
    }
}
