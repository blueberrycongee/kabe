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
    ) throws -> any DesktopSurfaceRenderer
}

/// Default renderer factory used by the coordinator. Web wallpapers are backed by
/// `WebWallpaperEngine`; video wallpapers by zero-copy Metal/VideoToolbox; scenes are delegated
/// to the pluggable `SceneSurfaceRendererFactory` seam for Phase 3.
@MainActor
public struct DefaultDesktopSurfaceRendererProvider: DesktopWallpaperRendererProviding {
    public var sceneFactory: SceneSurfaceRendererFactory
    public var ffmpegPath: String?

    public init(sceneFactory: SceneSurfaceRendererFactory = SceneSurfaceRendererFactory(), ffmpegPath: String? = nil) {
        self.sceneFactory = sceneFactory
        self.ffmpegPath = ffmpegPath
    }

    public func makeRenderer(
        project: WallpaperProject,
        display: DisplayDescriptor,
        resourceProvider: WallpaperResourceProvider
    ) throws -> any DesktopSurfaceRenderer {
        switch project.type {
        case .web:
            let vfs = try resourceProvider.makeVirtualFileSystem()
            let renderer = WebDesktopRenderer(frame: CGRect(origin: .zero, size: display.frame.size), vfs: vfs)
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
            return try sceneFactory.makeRenderer(project: project, display: display, resourceProvider: resourceProvider)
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
    private var isUserPaused = false

    public init(
        windowManager: DesktopWindowManager? = nil,
        powerMonitor: PowerAndOcclusionMonitor? = nil,
        inputTracker: GlobalInputTracker? = nil,
        audioMonitoringService: AudioMonitoringService = AudioMonitoringService(),
        telemetryCollector: TelemetryCollector = TelemetryCollector(),
        configStore: KabeConfigStore? = nil,
        rendererProvider: (any DesktopWallpaperRendererProviding)? = nil,
        assignmentMode: DisplayAssignmentMode = .independent
    ) {
        let windowManager = windowManager ?? DesktopWindowManager()
        self.windowManager = windowManager
        self.powerMonitor = powerMonitor ?? PowerAndOcclusionMonitor(displays: windowManager.displays)
        self.inputTracker = inputTracker ?? GlobalInputTracker(displays: windowManager.displays)
        self.audioMonitoringService = audioMonitoringService
        self.telemetryCollector = telemetryCollector
        self.configStore = configStore
        self.rendererProvider = rendererProvider ?? DefaultDesktopSurfaceRendererProvider()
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
        inputTracker.start()
        updateInputAndAudioActivity()
        if configStore?.configuration.audioCaptureEnabled == true {
            Task { [audioMonitoringService] in
                await audioMonitoringService.startSystemCapture()
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        powerMonitor.stopMonitoring()
        inputTracker.stop()
        stopAudioForwarding()
        Task { [audioMonitoringService] in
            await audioMonitoringService.stopSystemCapture()
        }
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
    ) throws -> any DesktopSurfaceRenderer {
        guard let display = windowManager.display(for: displayID) else {
            throw KabeError.fileNotFound("Display \(displayID)")
        }

        let renderer = try rendererProvider.makeRenderer(
            project: project,
            display: display,
            resourceProvider: resourceProvider
        )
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
    ) throws -> any DesktopSurfaceRenderer {
        let projectURL = directoryURL.appendingPathComponent("project.json")
        let project = try WallpaperProject(contentsOf: projectURL)
        let wallpaperID = project.workshopID ?? directoryURL.lastPathComponent
        return try loadWallpaper(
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
        let oldRenderer = renderersByDisplay[displayID]
        renderersByDisplay[displayID] = renderer
        if let wallpaperID {
            wallpaperIDsByDisplay[displayID] = wallpaperID
        } else {
            wallpaperIDsByDisplay.removeValue(forKey: displayID)
        }

        windowManager.setContentView(renderer.view, for: displayID)
        applyCurrentDecision(to: renderer, displayID: displayID)

        if let wallpaperID, let overrides = configStore?.configuration.propertyOverrides(for: wallpaperID), !overrides.isEmpty {
            renderer.updateUserProperties(overrides)
        } else if let project {
            renderer.updateUserProperties(UserPropertySet(project: project).effectiveValues)
        }

        oldRenderer?.teardown()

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
        renderersByDisplay.removeValue(forKey: displayID)?.teardown()
        wallpaperIDsByDisplay.removeValue(forKey: displayID)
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

    public func restoreConfiguredWallpapers() throws {
        guard let configuration = configStore?.configuration else { return }
        for display in windowManager.displays {
            guard let reference = configuration.activeWallpaper(forDisplay: display.id.description),
                  let directoryURL = reference.directoryURL else {
                continue
            }
            _ = try loadWallpaper(from: directoryURL, for: display.id, persist: false)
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
        if persist {
            _ = try? configStore?.update { configuration in
                configuration.powerPolicy = policy
            }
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
            guard powerMonitor.latestDecisions[displayID]?.isPlaying != false else { continue }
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
        stop()
        for renderer in renderersByDisplay.values {
            renderer.teardown()
        }
        renderersByDisplay.removeAll()
        wallpaperIDsByDisplay.removeAll()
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
            renderersByDisplay.removeValue(forKey: removedDisplay)?.teardown()
            wallpaperIDsByDisplay.removeValue(forKey: removedDisplay)
        }
        updateInputAndAudioActivity()
    }

    private func applyPowerDecisions(_ decisions: [DisplayID: DisplayPowerDecision]) {
        for (displayID, renderer) in renderersByDisplay {
            if let decision = decisions[displayID] {
                renderer.setPaused(!decision.isPlaying)
                renderer.setTargetFPS(decision.effectiveFPS)
                renderer.setMuted(decision.shouldMuteAudio)
            }
        }
        updateInputAndAudioActivity()
    }

    private func applyCurrentDecision(to renderer: any DesktopSurfaceRenderer, displayID: DisplayID) {
        let decision = powerMonitor.latestDecisions[displayID]
        let paused = decision.map { !$0.isPlaying } ?? isUserPaused
        renderer.setPaused(paused)
        renderer.setTargetFPS(decision?.effectiveFPS ?? powerMonitor.policy.targetFPS)
        renderer.setMuted(decision?.shouldMuteAudio ?? false)
    }

    private func updateInputAndAudioActivity() {
        let anyPlaying = renderersByDisplay.keys.contains { displayID in
            powerMonitor.latestDecisions[displayID]?.isPlaying ?? !isUserPaused
        }
        inputTracker.setPaused(!anyPlaying)
        updateAudioForwardingState(anyPlaying: anyPlaying)
    }

    private func updateAudioForwardingState(anyPlaying: Bool? = nil) {
        let active = anyPlaying ?? renderersByDisplay.keys.contains { displayID in
            powerMonitor.latestDecisions[displayID]?.isPlaying ?? !isUserPaused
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
        let states = powerMonitor.latestDecisions.values.map(\.playbackState)
        if states.contains(.playing) { return .playing }
        if let first = states.first { return first }
        return isUserPaused ? .pausedByUser : .stopped
    }
}
