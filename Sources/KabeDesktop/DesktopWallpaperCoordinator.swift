import AppKit
import Foundation
import KabeAudio
import KabeCore
import KabeVideo
import KabeWeb

@MainActor
public protocol DesktopWallpaperRendererProviding {
    func makeRenderer(
        project: WallpaperProject,
        display: DisplayDescriptor,
        resourceProvider: WallpaperResourceProvider
    ) async throws -> any DesktopSurfaceRenderer
}

/// Production renderers; only the scene factory needs to await Metal shader preparation.
@MainActor
public struct DefaultDesktopSurfaceRendererProvider: DesktopWallpaperRendererProviding {
    public var sceneFactory: SceneSurfaceRendererFactory
    public var ffmpegPath: String?
    private let configStore: KabeConfigStore?
    private let assetsPath: URL?
    private let telemetryCollector: TelemetryCollector

    public init(
        sceneFactory: SceneSurfaceRendererFactory? = nil, ffmpegPath: String? = nil,
        telemetryCollector: TelemetryCollector = TelemetryCollector(), configStore: KabeConfigStore? = nil,
        assetsPath: URL? = nil
    ) {
        self.assetsPath = assetsPath
        self.configStore = configStore
        self.telemetryCollector = telemetryCollector
        self.sceneFactory = sceneFactory ?? SceneSurfaceRendererFactory { project, display, resources in
            try await SceneDesktopRenderer(
                project: project, display: display, resourceProvider: resources,
                assetsPath: assetsPath ?? configStore?.configuration.assetsPath, telemetry: telemetryCollector)
        }
        self.ffmpegPath = ffmpegPath
    }

    public func makeRenderer(
        project: WallpaperProject,
        display: DisplayDescriptor,
        resourceProvider: WallpaperResourceProvider
    ) async throws -> any DesktopSurfaceRenderer {
        switch project.type {
        case .web:
            let vfs = try resourceProvider.makeRuntimeVFS(assetsPath: assetsPath ?? configStore?.configuration.assetsPath)
            let renderer = WebDesktopRenderer(
                frame: CGRect(origin: .zero, size: display.frame.size),
                vfs: vfs,
                telemetry: telemetryCollector
            )
            do {
                try renderer.loadWallpaper(project: project)
                return renderer
            } catch {
                renderer.teardown()
                throw error
            }
        case .video:
            let renderer = VideoDesktopRenderer(
                frame: CGRect(origin: .zero, size: display.frame.size),
                configuration: VideoPlaybackConfig(scalingMode: .fill),
                ffmpegPath: ffmpegPath
            )
            do {
                let file = project.file.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !file.isEmpty, let normalized = VFSPath.strictNormalize(file) else {
                    throw KabeError.invalidFormat("Video wallpaper project does not declare a valid file")
                }
                if let fileURL = resourceProvider.fileURL(for: normalized) {
                    try renderer.load(url: fileURL, autoPlay: true)
                } else {
                    let data = try resourceProvider.readData(normalized)
                    try renderer.load(data: data, fileExtension: (normalized as NSString).pathExtension, autoPlay: true)
                }
                return renderer
            } catch {
                renderer.teardown()
                throw error
            }
        case .scene:
            return try await sceneFactory.makeRenderer(project: project, display: display, resourceProvider: resourceProvider)
        case .application, .unknown:
            throw DesktopRendererFactoryError.unsupportedWallpaperType(project.type)
        }
    }
}

/// Coordinates multi-display desktop windows, renderer lifetime, global input, audio spectrum,
/// power/occlusion decisions, telemetry, and persisted configuration.
@MainActor
public final class DesktopWallpaperCoordinator {
    public let windowManager: DesktopWindowManager
    public let powerMonitor: PowerAndOcclusionMonitor
    public let inputTracker: GlobalInputTracker
    public let audioMonitoringService: AudioMonitoringService
    public let telemetryCollector: TelemetryCollector
    public let configStore: KabeConfigStore?
    public let rendererProvider: any DesktopWallpaperRendererProviding

    public private(set) var renderersByDisplay: [DisplayID: any DesktopSurfaceRenderer] = [:]
    public private(set) var wallpaperIDsByDisplay: [DisplayID: String] = [:]
    public private(set) var isRunning = false

    public var assignmentMode: DisplayAssignmentMode
    public var forwardsAudioSpectrum = true {
        didSet { updateAudioForwardingState() }
    }

    private var audioTimer: Timer?
    var isAudioForwardingActive: Bool { audioTimer != nil }
    private var wantsCapture = false
    private var captureTransition: Task<Void, Never>?
    private var isUserPaused = false
    private var isUserMuted = false
    private var pendingLoads: [DisplayID: UUID] = [:]
    private var audioReactiveDisplays: Set<DisplayID> = []
    private var playbackActivity: (any NSObjectProtocol)?

    public init(
        windowManager: DesktopWindowManager? = nil,
        powerMonitor: PowerAndOcclusionMonitor? = nil,
        inputTracker: GlobalInputTracker? = nil,
        audioMonitoringService: AudioMonitoringService = AudioMonitoringService(),
        telemetryCollector: TelemetryCollector = TelemetryCollector(),
        configStore: KabeConfigStore? = nil,
        assetsPath: URL? = nil,
        rendererProvider: (any DesktopWallpaperRendererProviding)? = nil,
        assignmentMode: DisplayAssignmentMode = .independent
    ) {
        let windowManager = windowManager ?? DesktopWindowManager()
        self.windowManager = windowManager
        self.powerMonitor = powerMonitor ?? PowerAndOcclusionMonitor(displays: windowManager.displays)
        self.inputTracker = inputTracker ?? GlobalInputTracker(
            displays: windowManager.displays,
            windowSnapshotProvider: self.powerMonitor.windowSnapshotProvider
        )
        if self.inputTracker.windowSnapshotProvider == nil {
            self.inputTracker.windowSnapshotProvider = self.powerMonitor.windowSnapshotProvider
        }
        self.audioMonitoringService = audioMonitoringService
        self.telemetryCollector = telemetryCollector
        self.configStore = configStore
        self.rendererProvider = rendererProvider ?? DefaultDesktopSurfaceRendererProvider(
            telemetryCollector: telemetryCollector, configStore: configStore, assetsPath: assetsPath)
        self.assignmentMode = assignmentMode

        if let configuredPolicy = configStore?.configuration.powerPolicy {
            self.powerMonitor.updatePolicy(configuredPolicy)
        }
        // A caller-supplied monitor is a test/customization seam and keeps its own providers;
        // the default production monitor is wired to the real audio service here.
        if powerMonitor == nil {
            self.powerMonitor.otherAudioPlayingProvider = { [audioMonitoringService] in
                audioMonitoringService.isOtherAudioPlaying
            }
        }
        wireEvents()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        powerMonitor.startMonitoring()
        updateInputAndAudioActivity()
        inputTracker.start()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        powerMonitor.stopMonitoring()
        inputTracker.stop()
        stopAudioForwarding()
        setCaptureActive(false)
        setPlaybackActivityActive(false)
    }

    /// Hot-loads or hot-swaps a wallpaper on one display. The replacement renderer is fully
    /// created before the old one is torn down, so failures do not leave a blank desktop.
    @discardableResult
    public func loadWallpaper(
        project: WallpaperProject,
        resourceProvider: WallpaperResourceProvider,
        for displayID: DisplayID,
        wallpaperID: String? = nil,
        persist: Bool = false
    ) async throws -> any DesktopSurfaceRenderer {
        guard let display = windowManager.display(for: displayID) else {
            throw KabeError.fileNotFound("Display \(displayID)")
        }

        let load = UUID()
        pendingLoads[displayID] = load
        defer { if pendingLoads[displayID] == load { pendingLoads[displayID] = nil } }
        let renderer = try await rendererProvider.makeRenderer(
            project: project,
            display: display,
            resourceProvider: resourceProvider
        )
        guard !Task.isCancelled, pendingLoads[displayID] == load else {
            renderer.teardown()
            throw CancellationError()
        }
        install(
            renderer: renderer,
            project: project,
            displayID: displayID,
            wallpaperID: wallpaperID,
            persist: persist,
            directoryURL: resourceProvider.directoryURL
        )
        return renderer
    }

    @discardableResult
    public func loadWallpaper(
        from directoryURL: URL,
        for displayID: DisplayID,
        persist: Bool = false
    ) async throws -> any DesktopSurfaceRenderer {
        let projectURL = directoryURL.appendingPathComponent("project.json")
        let project = try WallpaperProject(contentsOf: projectURL)
        let wallpaperID = project.workshopID ?? directoryURL.lastPathComponent
        return try await loadWallpaper(
            project: project,
            resourceProvider: .directory(directoryURL.standardizedFileURL),
            for: displayID,
            wallpaperID: wallpaperID,
            persist: persist
        )
    }

    /// Installs an already-created renderer. This is the primary test seam for coordinator
    /// behavior because it does not require real video/WebKit/scene assets.
    public func install(
        renderer: any DesktopSurfaceRenderer,
        project: WallpaperProject? = nil,
        displayID: DisplayID,
        wallpaperID: String? = nil,
        persist: Bool = false,
        directoryURL: URL? = nil
    ) {
        pendingLoads[displayID] = nil
        let oldRenderer = renderersByDisplay[displayID]
        renderersByDisplay[displayID] = renderer
        if let wallpaperID {
            wallpaperIDsByDisplay[displayID] = wallpaperID
        } else {
            wallpaperIDsByDisplay.removeValue(forKey: displayID)
        }
        let needsAudio = project.map { $0.general.supportsAudioProcessing || $0.type == .web } ?? true
        if needsAudio {
            audioReactiveDisplays.insert(displayID)
        } else {
            audioReactiveDisplays.remove(displayID)
        }

        windowManager.setContentView(renderer.view, for: displayID)
        var effectiveProperties = project.map { UserPropertySet(project: $0).effectiveValues } ?? [:]
        if let wallpaperID, let overrides = configStore?.configuration.propertyOverrides(for: wallpaperID), !overrides.isEmpty {
            effectiveProperties.merge(overrides) { _, new in new }
        }
        if !effectiveProperties.isEmpty {
            renderer.updateUserProperties(effectiveProperties)
        }

        oldRenderer?.teardown()
        applyCurrentDecision(to: renderer, displayID: displayID)

        if persist, let wallpaperID {
            _ = try? configStore?.update { configuration in
                configuration.setActiveWallpaper(
                    ActiveWallpaperReference(wallpaperID: wallpaperID, directoryURL: directoryURL),
                    forDisplay: displayID.description
                )
            }
        }
        updateInputAndAudioActivity()
    }

    public func unloadWallpaper(for displayID: DisplayID, persist: Bool = false) {
        pendingLoads[displayID] = nil
        renderersByDisplay.removeValue(forKey: displayID)?.teardown()
        wallpaperIDsByDisplay.removeValue(forKey: displayID)
        audioReactiveDisplays.remove(displayID)
        windowManager.setContentView(nil, for: displayID)
        if persist {
            _ = try? configStore?.update { configuration in
                configuration.setActiveWallpaper(nil, forDisplay: displayID.description)
            }
        }
        updateInputAndAudioActivity()
    }

    public func renderer(for displayID: DisplayID) -> (any DesktopSurfaceRenderer)? {
        renderersByDisplay[displayID]
    }

    public func restoreConfiguredWallpapers() async throws {
        guard let configuration = configStore?.configuration else { return }
        for display in windowManager.displays {
            guard let reference = configuration.activeWallpaper(forDisplay: display.id.description),
                  let directoryURL = reference.directoryURL else {
                continue
            }
            _ = try await loadWallpaper(from: directoryURL, for: display.id, persist: false)
        }
    }

    public func setUserPaused(_ paused: Bool) {
        guard isUserPaused != paused else { return }
        isUserPaused = paused
        powerMonitor.setUserPaused(paused)
        // If no display decision exists yet (for example before the first monitor callback),
        // still apply the user intent immediately.
        if powerMonitor.latestDecisions.isEmpty {
            for renderer in renderersByDisplay.values {
                renderer.setPaused(paused)
            }
            updateInputAndAudioActivity()
        }
    }

    public func updatePowerPolicy(_ policy: PowerPolicy, persist: Bool = false) {
        powerMonitor.updatePolicy(policy)
        for renderer in renderersByDisplay.values { renderer.setResolutionScale(policy.resolutionScale) }
        if persist {
            _ = try? configStore?.update { configuration in
                configuration.powerPolicy = policy
            }
        }
    }

    public func setUserMuted(_ muted: Bool) {
        isUserMuted = muted
        for (id, renderer) in renderersByDisplay {
            renderer.setMuted(muted || powerMonitor.latestDecisions[id]?.shouldMuteAudio == true)
        }
    }

    public func updateUserProperties(_ properties: [String: UserPropertyValue], for displayID: DisplayID? = nil) {
        if let displayID {
            renderersByDisplay[displayID]?.updateUserProperties(properties)
        } else {
            for renderer in renderersByDisplay.values {
                renderer.updateUserProperties(properties)
            }
        }
    }

    public func setUserProperty(
        _ value: UserPropertyValue?,
        key: String,
        wallpaperID: String,
        persist: Bool = true
    ) {
        if persist {
            _ = try? configStore?.update { configuration in
                configuration.setPropertyOverride(value, key: key, wallpaperID: wallpaperID)
            }
        }
        for (displayID, id) in wallpaperIDsByDisplay where id == wallpaperID {
            guard let renderer = renderersByDisplay[displayID] else { continue }
            if let value {
                renderer.updateUserProperties([key: value])
            } else if let overrides = configStore?.configuration.propertyOverrides(for: wallpaperID) {
                renderer.updateUserProperties(overrides)
            }
        }
    }

    /// Test seam and immediate forwarding path for audio analyzers. In normal operation the
    /// low-frequency timer calls this only while at least one display is actively playing.
    public func forwardAudioSpectrumNow() {
        guard forwardsAudioSpectrum else { return }
        let snapshot = audioMonitoringService.latestSnapshot
        for (displayID, renderer) in renderersByDisplay {
            guard audioReactiveDisplays.contains(displayID),
                  powerMonitor.latestDecisions[displayID]?.isPlaying != false else { continue }
            renderer.updateAudioSpectrum(snapshot)
        }
    }

    public func recordFrame(durationMilliseconds: Double, timestamp: TimeInterval? = nil) {
        telemetryCollector.recordFrame(durationMilliseconds: durationMilliseconds, timestamp: timestamp)
    }

    public func currentMetrics() -> PerformanceMetrics {
        telemetryCollector.setPlaybackState(aggregatePlaybackState())
        return telemetryCollector.metrics()
    }

    public func teardown() {
        pendingLoads.removeAll()
        stop()
        for renderer in renderersByDisplay.values {
            renderer.teardown()
        }
        renderersByDisplay.removeAll()
        wallpaperIDsByDisplay.removeAll()
        audioReactiveDisplays.removeAll()
        windowManager.teardown()
        powerMonitor.teardown()
    }

    private func wireEvents() {
        powerMonitor.onDecisionsChanged = { [weak self] decisions in
            self?.applyPowerDecisions(decisions)
        }
        inputTracker.onPointerEvent = { [weak self] event in
            guard let renderer = self?.renderersByDisplay[event.displayID] else { return }
            renderer.updatePointer(event: event)
        }
        windowManager.onDisplaysChanged = { [weak self] displays, result in
            self?.handleDisplaysChanged(displays: displays, removedDisplays: result.removedDisplays)
        }
    }

    private func handleDisplaysChanged(displays: [DisplayDescriptor], removedDisplays: [DisplayID]) {
        inputTracker.updateDisplays(displays)
        powerMonitor.updateDisplays(displays)
        for removedDisplay in removedDisplays {
            pendingLoads[removedDisplay] = nil
            renderersByDisplay.removeValue(forKey: removedDisplay)?.teardown()
            wallpaperIDsByDisplay.removeValue(forKey: removedDisplay)
            audioReactiveDisplays.remove(removedDisplay)
        }
        updateInputAndAudioActivity()
    }

    private func applyPowerDecisions(_ decisions: [DisplayID: DisplayPowerDecision]) {
        for (displayID, renderer) in renderersByDisplay {
            if let decision = decisions[displayID] {
                apply(decision, to: renderer)
            }
        }
        updateInputAndAudioActivity()
    }

    private func applyCurrentDecision(to renderer: any DesktopSurfaceRenderer, displayID: DisplayID) {
        renderer.setResolutionScale(powerMonitor.policy.resolutionScale)
        apply(powerMonitor.latestDecisions[displayID] ?? DisplayPowerDecision(
            playbackState: isUserPaused ? .pausedByUser : .playing,
            effectiveFPS: powerMonitor.policy.targetFPS, shouldMuteAudio: false), to: renderer)
    }

    private func apply(_ decision: DisplayPowerDecision, to renderer: any DesktopSurfaceRenderer) {
        renderer.setMuted(isUserMuted || decision.shouldMuteAudio)
        renderer.setTargetFPS(decision.effectiveFPS)
        renderer.setPaused(!decision.isPlaying)
    }

    private func updateInputAndAudioActivity() {
        let anyPlaying = renderersByDisplay.keys.contains { displayID in
            powerMonitor.latestDecisions[displayID]?.isPlaying ?? !isUserPaused
        }
        let anyAudioReactivePlaying = renderersByDisplay.keys.contains { displayID in
            audioReactiveDisplays.contains(displayID)
                && (powerMonitor.latestDecisions[displayID]?.isPlaying ?? !isUserPaused)
        }
        inputTracker.setPaused(!anyPlaying)
        setPlaybackActivityActive(isRunning && anyPlaying)
        updateAudioForwardingState(anyPlaying: anyAudioReactivePlaying)
        setCaptureActive(isRunning && anyAudioReactivePlaying && configStore?.configuration.audioCaptureEnabled == true)
    }

    private func setPlaybackActivityActive(_ active: Bool) {
        if active {
            guard playbackActivity == nil else { return }
            // Prevent macOS App Nap from suspending live desktop rendering when Kabe runs as a
            // menu-bar-only (.accessory) process with no normal foreground window, while still
            // allowing normal idle display/system sleep.
            playbackActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Rendering active desktop wallpaper"
            )
        } else if let activity = playbackActivity {
            ProcessInfo.processInfo.endActivity(activity)
            playbackActivity = nil
        }
    }

    private func setCaptureActive(_ active: Bool) {
        guard wantsCapture != active else { return }
        wantsCapture = active
        // SCStream startup can suspend for permission. Never race it against stop or restart.
        captureTransition = Task { [captureTransition, audioMonitoringService] in
            await captureTransition?.value
            if active { await audioMonitoringService.startSystemCapture() }
            else { await audioMonitoringService.stopSystemCapture() }
        }
    }

    private func updateAudioForwardingState(anyPlaying: Bool? = nil) {
        let active = anyPlaying ?? renderersByDisplay.keys.contains { displayID in
            audioReactiveDisplays.contains(displayID)
                && (powerMonitor.latestDecisions[displayID]?.isPlaying ?? !isUserPaused)
        }
        if active && forwardsAudioSpectrum && isRunning {
            startAudioForwardingIfNeeded()
        } else {
            stopAudioForwarding()
        }
    }

    private func startAudioForwardingIfNeeded() {
        guard audioTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.forwardAudioSpectrumNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        audioTimer = timer
    }

    private func stopAudioForwarding() {
        audioTimer?.invalidate()
        audioTimer = nil
    }

    private func aggregatePlaybackState() -> PlaybackState {
        guard !renderersByDisplay.isEmpty else { return .stopped }
        let states = renderersByDisplay.keys.compactMap { powerMonitor.latestDecisions[$0]?.playbackState }
        if states.contains(.playing) { return .playing }
        if let first = states.first { return first }
        return isUserPaused ? .pausedByUser : .stopped
    }
}
