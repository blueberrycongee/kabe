import AppKit
import Darwin
import Foundation
import KabeCore
import KabeDesktop
import KabeScene
import KabeVideo
@preconcurrency import MetalKit
import OSLog
@preconcurrency import QuartzCore
import ScreenSaver

// MARK: - Non-Isolated Lifecycle Cleanup Token

/// Holds notification observer tokens and the active async load task so `deinit`
/// (which is `nonisolated` under Swift 6 strict concurrency) can clean up safely.
private final class ScreenSaverLifecycleToken: @unchecked Sendable {
    private let lock = NSLock()
    private var distributedObservers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    private var loadTask: Task<Void, Never>?

    func addDistributedObserver(_ token: any NSObjectProtocol) {
        lock.lock()
        distributedObservers.append(token)
        lock.unlock()
    }

    func addWorkspaceObserver(_ token: any NSObjectProtocol) {
        lock.lock()
        workspaceObservers.append(token)
        lock.unlock()
    }

    func setLoadTask(_ task: Task<Void, Never>?) {
        lock.lock()
        let previous = loadTask
        loadTask = task
        lock.unlock()
        previous?.cancel()
    }

    func cancelLoadTask() {
        setLoadTask(nil)
    }

    func removeAllObservers() {
        lock.lock()
        let dist = distributedObservers
        let ws = workspaceObservers
        distributedObservers.removeAll()
        workspaceObservers.removeAll()
        let task = loadTask
        loadTask = nil
        lock.unlock()

        task?.cancel()
        let distributedCenter = DistributedNotificationCenter.default()
        for observer in dist {
            distributedCenter.removeObserver(observer)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in ws {
            workspaceCenter.removeObserver(observer)
        }
    }
}

// MARK: - Scene Metal Surface

@MainActor
private final class LockScreenSceneView: MTKView, MTKViewDelegate {
    private nonisolated static let log = Logger(subsystem: "dev.blueberrycongee.kabe.screensaver", category: "scene")

    private let commandQueue: any MTLCommandQueue
    private let inFlightSemaphore = DispatchSemaphore(value: 2)
    private let maxRenderWidth: CGFloat
    private let resolutionScale: CGFloat

    private var sceneRenderer: SceneRenderer?
    private var lastFrameTime: CFTimeInterval?
    private var renderingPaused = true

    init(
        frame: NSRect,
        device: any MTLDevice,
        commandQueue: any MTLCommandQueue,
        sceneRenderer: SceneRenderer,
        targetFPS: Int,
        resolutionScale: Float,
        isPreview: Bool
    ) {
        self.commandQueue = commandQueue
        self.sceneRenderer = sceneRenderer
        self.maxRenderWidth = isPreview ? 960 : 1920
        self.resolutionScale = CGFloat(min(1.0, max(0.25, isPreview ? min(resolutionScale, 0.75) : resolutionScale)))

        super.init(frame: frame, device: device)

        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1.0)
        preferredFramesPerSecond = isPreview ? 30 : min(60, max(1, targetFPS))
        enableSetNeedsDisplay = false
        autoResizeDrawable = false
        isPaused = true

        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.isOpaque = true
            metalLayer.maximumDrawableCount = 3
            metalLayer.allowsNextDrawableTimeout = true
        }

        delegate = self
        resizeDrawable()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isOpaque: Bool { true }

    override func layout() {
        super.layout()
        resizeDrawable()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeDrawable()
    }

    func setRenderingPaused(_ paused: Bool) {
        renderingPaused = paused
        isPaused = paused
        if paused {
            lastFrameTime = nil
        }
        sceneRenderer?.setPaused(paused)
    }

    func teardown() {
        renderingPaused = true
        isPaused = true
        delegate = nil
        lastFrameTime = nil
        sceneRenderer?.setPaused(true)
        sceneRenderer?.teardown()
        sceneRenderer = nil
        releaseDrawables()
        removeFromSuperview()
    }

    private func resizeDrawable() {
        let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let rawWidth = max(1, bounds.width * backing)
        let capScale = rawWidth > maxRenderWidth ? (maxRenderWidth / rawWidth) : 1.0
        let effectiveScale = backing * resolutionScale * capScale
        let size = CGSize(
            width: max(1, (bounds.width * effectiveScale).rounded()),
            height: max(1, (bounds.height * effectiveScale).rounded())
        )
        if drawableSize != size {
            drawableSize = size
        }
        if let metalLayer = layer as? CAMetalLayer, metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard !renderingPaused, let scene = sceneRenderer else { return }
        guard inFlightSemaphore.wait(timeout: .now()) == .success else { return }

        autoreleasepool {
            guard let metalLayer = layer as? CAMetalLayer else {
                inFlightSemaphore.signal()
                return
            }
            if drawableSize.width >= 1, drawableSize.height >= 1, metalLayer.drawableSize != drawableSize {
                metalLayer.drawableSize = drawableSize
            }
            guard let drawable = metalLayer.nextDrawable(),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                inFlightSemaphore.signal()
                return
            }

            let now = CACurrentMediaTime()
            let rawDT = lastFrameTime.map { now - $0 } ?? 0
            let clampedDT = min(0.1, max(0, rawDT))

            do {
                try scene.render(to: drawable.texture, commandBuffer: commandBuffer, deltaTime: clampedDT)
                lastFrameTime = now
                commandBuffer.present(drawable)
                let semaphore = inFlightSemaphore
                commandBuffer.addCompletedHandler { _ in
                    semaphore.signal()
                }
                commandBuffer.commit()
            } catch {
                inFlightSemaphore.signal()
                Self.log.error("Lock screen scene render failed: \(error.localizedDescription, privacy: .public)")
                setRenderingPaused(true)
            }
        }
    }
}

// MARK: - Fallback Backdrop & Watermark View

@MainActor
private final class LockScreenBackdropView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let previewLayer = CALayer()
    private let scrimLayer = CAGradientLayer()
    private let titleField: NSTextField
    private let subtitleField: NSTextField
    private let isPreviewMode: Bool

    init(frame: NSRect, isPreview: Bool) {
        self.isPreviewMode = isPreview
        self.titleField = NSTextField(labelWithString: "KABE")
        self.subtitleField = NSTextField(labelWithString: "Open Kabe to choose a live wallpaper")
        super.init(frame: frame)

        wantsLayer = true
        guard let rootLayer = layer else { return }

        gradientLayer.colors = [
            NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.13, alpha: 1.0).cgColor,
            NSColor(calibratedRed: 0.09, green: 0.12, blue: 0.21, alpha: 1.0).cgColor,
            NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0).cgColor,
        ]
        gradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)
        rootLayer.addSublayer(gradientLayer)

        previewLayer.contentsGravity = .resizeAspectFill
        previewLayer.masksToBounds = true
        previewLayer.isHidden = true
        rootLayer.addSublayer(previewLayer)

        scrimLayer.colors = [
            NSColor(calibratedWhite: 0.0, alpha: 0.0).cgColor,
            NSColor(calibratedWhite: 0.0, alpha: 0.35).cgColor,
        ]
        scrimLayer.startPoint = CGPoint(x: 0.5, y: 0.4)
        scrimLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        scrimLayer.isHidden = true
        rootLayer.addSublayer(scrimLayer)

        titleField.font = NSFont.systemFont(ofSize: isPreview ? 16 : 36, weight: .semibold)
        titleField.textColor = NSColor(calibratedWhite: 1.0, alpha: 0.72)
        titleField.alignment = .center
        titleField.isBezeled = false
        titleField.drawsBackground = false
        titleField.isEditable = false
        titleField.isSelectable = false

        subtitleField.font = NSFont.systemFont(ofSize: isPreview ? 9 : 14, weight: .regular)
        subtitleField.textColor = NSColor(calibratedWhite: 1.0, alpha: 0.45)
        subtitleField.alignment = .center
        subtitleField.isBezeled = false
        subtitleField.drawsBackground = false
        subtitleField.isEditable = false
        subtitleField.isSelectable = false

        addSubview(titleField)
        addSubview(subtitleField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func showWatermark(title: String = "KABE", subtitle: String = "Open Kabe to choose a live wallpaper") {
        previewLayer.contents = nil
        previewLayer.isHidden = true
        scrimLayer.isHidden = true
        titleField.stringValue = title
        subtitleField.stringValue = subtitle
        titleField.isHidden = false
        subtitleField.isHidden = false
        needsLayout = true
    }

    func showPreviewImage(at url: URL?, caption: String? = nil) {
        guard let url, let image = NSImage(contentsOf: url) else {
            showWatermark(subtitle: caption ?? "Open Kabe to choose a live wallpaper")
            return
        }
        var rect = CGRect(origin: .zero, size: image.size)
        if let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            previewLayer.contents = cgImage
        } else {
            previewLayer.contents = image
        }
        previewLayer.isHidden = false
        scrimLayer.isHidden = (caption == nil)
        titleField.isHidden = true
        if let caption, !isPreviewMode {
            subtitleField.stringValue = caption
            subtitleField.isHidden = false
        } else {
            subtitleField.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        previewLayer.frame = bounds
        scrimLayer.frame = bounds
        CATransaction.commit()

        let titleHeight: CGFloat = isPreviewMode ? 22 : 46
        let subtitleHeight: CGFloat = isPreviewMode ? 14 : 22
        let centerY = bounds.midY
        if !titleField.isHidden {
            titleField.frame = NSRect(x: 16, y: centerY - 2, width: max(0, bounds.width - 32), height: titleHeight)
            subtitleField.frame = NSRect(x: 16, y: centerY - subtitleHeight - 6, width: max(0, bounds.width - 32), height: subtitleHeight)
        } else if !subtitleField.isHidden {
            subtitleField.frame = NSRect(x: 24, y: 24, width: max(0, bounds.width - 48), height: subtitleHeight)
        }
    }
}

// MARK: - Configure Sheet Controller

@MainActor
private final class KabeScreenSaverConfigureController: NSObject {
    let window: NSWindow
    private let popup: NSPopUpButton
    private var entries: [(id: String?, title: String)] = []
    private let onSelectionSaved: (String?) -> Void

    init(
        items: [WorkshopItem],
        currentSelectionID: String?,
        onSelectionSaved: @escaping (String?) -> Void
    ) {
        self.onSelectionSaved = onSelectionSaved

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 224),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Kabe Lock Screen"
        panel.isReleasedWhenClosed = false
        self.window = panel
        self.popup = NSPopUpButton(frame: .zero, pullsDown: false)

        super.init()

        buildEntries(items: items)
        buildUI(currentSelectionID: currentSelectionID)
    }

    private func buildEntries(items: [WorkshopItem]) {
        entries = [(nil, "Follow Primary Desktop Wallpaper (Automatic)")]
        for item in items {
            let displayName = item.project.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = displayName.isEmpty ? item.id : displayName
            let kindBadge: String
            switch item.project.type {
            case .scene: kindBadge = "Scene"
            case .video: kindBadge = "Video"
            case .web: kindBadge = "Web Preview"
            case .application: kindBadge = "App Preview"
            case .unknown: kindBadge = "Wallpaper"
            }
            entries.append((item.id, "\(name) [\(kindBadge)]"))
        }
    }

    private func buildUI(currentSelectionID: String?) {
        guard let contentView = window.contentView else { return }

        let heading = NSTextField(labelWithString: "Kabe Lock Screen Wallpaper")
        heading.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        heading.frame = NSRect(x: 20, y: 178, width: 420, height: 22)
        contentView.addSubview(heading)

        let description = NSTextField(
            wrappingLabelWithString: "Choose a live Metal scene or video wallpaper from your Kabe library, or follow your primary desktop wallpaper automatically. Audio is muted on the Lock Screen."
        )
        description.font = NSFont.systemFont(ofSize: 12)
        description.textColor = .secondaryLabelColor
        description.frame = NSRect(x: 20, y: 124, width: 420, height: 46)
        contentView.addSubview(description)

        let label = NSTextField(labelWithString: "Wallpaper:")
        label.font = NSFont.systemFont(ofSize: 13)
        label.frame = NSRect(x: 20, y: 84, width: 76, height: 22)
        contentView.addSubview(label)

        popup.removeAllItems()
        for entry in entries {
            popup.addItem(withTitle: entry.title)
        }
        if let currentSelectionID,
           let matchIndex = entries.firstIndex(where: { $0.id == currentSelectionID }) {
            popup.selectItem(at: matchIndex)
        } else {
            popup.selectItem(at: 0)
        }
        popup.frame = NSRect(x: 100, y: 80, width: 340, height: 28)
        contentView.addSubview(popup)

        let openKabeButton = NSButton(title: "Open Kabe.app", target: self, action: #selector(openKabeApp))
        openKabeButton.bezelStyle = .rounded
        openKabeButton.frame = NSRect(x: 20, y: 20, width: 132, height: 32)
        contentView.addSubview(openKabeButton)

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelTapped))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 266, y: 20, width: 82, height: 32)
        contentView.addSubview(cancelButton)

        let saveButton = NSButton(title: "Save", target: self, action: #selector(saveTapped))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.frame = NSRect(x: 358, y: 20, width: 82, height: 32)
        contentView.addSubview(saveButton)
    }

    @objc private func openKabeApp() {
        Task.detached(priority: .userInitiated) {
            let client = KabeIPCClient()
            if client.isServerReachable(timeout: 0.3) {
                _ = try? await client.send(.openMainWindow, timeout: 1.5)
            }
        }

        let workspace = NSWorkspace.shared
        let appURL = workspace.urlForApplication(withBundleIdentifier: "dev.blueberrycongee.kabe")
            ?? URL(fileURLWithPath: "/Applications/Kabe.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: appURL.path(percentEncoded: false)) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            workspace.openApplication(at: appURL, configuration: config, completionHandler: nil)
        }
    }

    @objc private func cancelTapped() {
        closeSheet()
    }

    @objc private func saveTapped() {
        let index = popup.indexOfSelectedItem
        let selectedID: String? = (index >= 0 && index < entries.count) ? entries[index].id : nil
        onSelectionSaved(selectedID)
        closeSheet()
    }

    private func closeSheet() {
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            window.orderOut(nil)
        }
    }
}

// MARK: - KabeScreenSaverView

/// Native macOS Lock Screen / Screen Saver view powered by Kabe's Metal Scene and Video engines.
/// Hardened for macOS 14/15/16 `WallpaperLegacyExtension` lifecycle semantics.
@objc(KabeScreenSaverView)
@MainActor
public final class KabeScreenSaverView: ScreenSaverView {
    private nonisolated static let log = Logger(subsystem: "dev.blueberrycongee.kabe.screensaver", category: "lifecycle")
    private nonisolated static let defaultsModuleName = "dev.blueberrycongee.kabe.screensaver"
    private nonisolated static let lockScreenWallpaperIDKey = "lockScreenWallpaperID"
    private nonisolated static let kabeAppDefaultsSuite = "dev.blueberrycongee.kabe"
    private nonisolated static let followDesktopSentinel = "__follow_desktop__"

    private let lifecycle = ScreenSaverLifecycleToken()
    private let backdropView: LockScreenBackdropView

    private var sceneView: LockScreenSceneView?
    private var videoRenderer: VideoDesktopRenderer?
    private var configureController: KabeScreenSaverConfigureController?
    private var loadedWallpaperID: String?
    private var isTornDownForStop = false

    public override init?(frame: NSRect, isPreview: Bool) {
        self.backdropView = LockScreenBackdropView(frame: NSRect(origin: .zero, size: frame.size), isPreview: isPreview)
        super.init(frame: frame, isPreview: isPreview)

        animationTimeInterval = 1.0 / 30.0
        wantsLayer = true
        backdropView.autoresizingMask = [.width, .height]
        addSubview(backdropView)

        installLifecycleObservers()
    }

    public required init?(coder: NSCoder) {
        self.backdropView = LockScreenBackdropView(frame: .zero, isPreview: false)
        super.init(coder: coder)

        animationTimeInterval = 1.0 / 30.0
        wantsLayer = true
        backdropView.frame = bounds
        backdropView.autoresizingMask = [.width, .height]
        addSubview(backdropView)

        installLifecycleObservers()
    }

    deinit {
        lifecycle.removeAllObservers()
    }

    // MARK: - ScreenSaverView Lifecycle

    public override func startAnimation() {
        super.startAnimation()
        isTornDownForStop = false

        if let sceneView {
            sceneView.setRenderingPaused(false)
            return
        }
        if let videoRenderer {
            videoRenderer.setPaused(false)
            return
        }
        loadConfiguredWallpaper()
    }

    public override func stopAnimation() {
        isTornDownForStop = true
        teardownActiveRenderer(keepBackdrop: true)
        super.stopAnimation()
    }

    public override func animateOneFrame() {
        // Metal scene rendering and hardware video playback run on their own CVDisplayLink/MTKView cadence.
    }

    public override func layout() {
        super.layout()
        backdropView.frame = bounds
        sceneView?.frame = bounds
        videoRenderer?.view.frame = bounds
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            isTornDownForStop = true
            teardownActiveRenderer(keepBackdrop: true)
        }
    }

    // MARK: - Configure Sheet

    public override var hasConfigureSheet: Bool { true }

    public override var configureSheet: NSWindow? {
        let context = loadKabeContext()
        let items = discoverWorkshops(config: context.configuration, homeDirectory: context.homeDirectory)
        let currentSelection = resolveExplicitLockScreenWallpaperID(rawConfigDictionary: context.rawConfigDictionary)

        let controller = KabeScreenSaverConfigureController(
            items: items,
            currentSelectionID: currentSelection
        ) { [weak self] selectedID in
            self?.persistLockScreenWallpaperID(selectedID)
            self?.reloadWallpaperAfterConfigurationChange()
        }
        configureController = controller
        return controller.window
    }

    // MARK: - macOS Sonoma/Sequoia/Tahoe WallpaperLegacyExtension Hardening

    private func installLifecycleObservers() {
        let distributedCenter = DistributedNotificationCenter.default()
        let stopNotifications: [Notification.Name] = [
            Notification.Name("com.apple.screensaver.willstop"),
            Notification.Name("com.apple.screensaver.didstop"),
        ]
        for name in stopNotifications {
            let token = distributedCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleExternalStopSignal(reason: name.rawValue)
                }
            }
            lifecycle.addDistributedObserver(token)
        }

        if !isPreview {
            let unlockToken = distributedCenter.addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleExternalStopSignal(reason: "com.apple.screenIsUnlocked")
                }
            }
            lifecycle.addDistributedObserver(unlockToken)
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let sleepNotifications: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in sleepNotifications {
            let token = workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleExternalStopSignal(reason: name.rawValue)
                }
            }
            lifecycle.addWorkspaceObserver(token)
        }
    }

    private func handleExternalStopSignal(reason: String) {
        Self.log.notice("Received external lock-screen stop signal (\(reason, privacy: .public)); tearing down GPU resources.")
        isTornDownForStop = true
        teardownActiveRenderer(keepBackdrop: true)
        if isAnimating {
            super.stopAnimation()
        }
    }

    private func teardownActiveRenderer(keepBackdrop: Bool) {
        lifecycle.cancelLoadTask()

        if let sceneView {
            sceneView.teardown()
            self.sceneView = nil
        }

        if let videoRenderer {
            videoRenderer.setPaused(true)
            videoRenderer.controller.stop()
            videoRenderer.teardown()
            self.videoRenderer = nil
        }

        loadedWallpaperID = nil
        if !keepBackdrop {
            backdropView.showWatermark()
        }
    }

    // MARK: - Config & Wallpaper Resolution

    private struct ResolvedKabeContext {
        let homeDirectory: URL
        let configuration: KabeConfiguration
        let rawConfigDictionary: [String: Any]
    }

    private func candidateHomeDirectories() -> [URL] {
        var candidates: [URL] = [FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL]
        if let pw = getpwuid(getuid()), let dirCString = pw.pointee.pw_dir {
            let realHome = URL(fileURLWithPath: String(cString: dirCString), isDirectory: true).standardizedFileURL
            if !candidates.contains(realHome) {
                candidates.append(realHome)
            }
        }
        return candidates
    }

    private func loadKabeContext() -> ResolvedKabeContext {
        let candidates = candidateHomeDirectories()
        for home in candidates {
            let configURL = KabeConfigStore.defaultFileURL(homeDirectory: home)
            if FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)) {
                let rawDict: [String: Any]
                if let data = try? Data(contentsOf: configURL),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    rawDict = parsed
                } else {
                    rawDict = [:]
                }
                let config = (try? KabeConfigStore(fileURL: configURL).configuration) ?? KabeConfiguration()
                return ResolvedKabeContext(
                    homeDirectory: home,
                    configuration: config,
                    rawConfigDictionary: rawDict
                )
            }
        }

        // Fallback to first candidate home directory that contains Kabe/Workshops.
        for home in candidates {
            let workshopsDir = WorkshopScanner.defaultKabeWorkshopsDirectory(homeDirectory: home)
            if FileManager.default.fileExists(atPath: workshopsDir.path(percentEncoded: false)) {
                return ResolvedKabeContext(
                    homeDirectory: home,
                    configuration: KabeConfiguration(),
                    rawConfigDictionary: [:]
                )
            }
        }

        return ResolvedKabeContext(
            homeDirectory: candidates[0],
            configuration: KabeConfiguration(),
            rawConfigDictionary: [:]
        )
    }

    private func resolveExplicitLockScreenWallpaperID(rawConfigDictionary: [String: Any]) -> String? {
        if let saverDefaults = ScreenSaverDefaults(forModuleWithName: Self.defaultsModuleName),
           let stored = saverDefaults.string(forKey: Self.lockScreenWallpaperIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return stored == Self.followDesktopSentinel ? nil : stored
        }

        if let appDefaults = UserDefaults(suiteName: Self.kabeAppDefaultsSuite),
           let stored = appDefaults.string(forKey: Self.lockScreenWallpaperIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty,
           stored != Self.followDesktopSentinel {
            return stored
        }

        if let stored = (rawConfigDictionary[Self.lockScreenWallpaperIDKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty,
           stored != Self.followDesktopSentinel {
            return stored
        }

        return nil
    }

    private func persistLockScreenWallpaperID(_ wallpaperID: String?) {
        guard let saverDefaults = ScreenSaverDefaults(forModuleWithName: Self.defaultsModuleName) else { return }
        if let wallpaperID, !wallpaperID.isEmpty {
            saverDefaults.set(wallpaperID, forKey: Self.lockScreenWallpaperIDKey)
        } else {
            saverDefaults.set(Self.followDesktopSentinel, forKey: Self.lockScreenWallpaperIDKey)
        }
        saverDefaults.synchronize()
    }

    private func discoverWorkshops(config: KabeConfiguration, homeDirectory: URL) -> [WorkshopItem] {
        let defaultRoots = WorkshopScanner.defaultWorkshopRoots(homeDirectory: homeDirectory)
        let scanner = WorkshopScanner(
            workshopRoots: defaultRoots,
            assetsPaths: WorkshopScanner.defaultAssetsPaths(homeDirectory: homeDirectory),
            additionalWorkshopRoots: config.customWorkshopPaths,
            additionalAssetsPaths: config.assetsPath.map { [$0] } ?? []
        )
        return scanner.scan()
    }

    private func resolveTargetWallpaper(context: ResolvedKabeContext) -> WorkshopItem? {
        let config = context.configuration
        let scanner = WorkshopScanner(
            workshopRoots: WorkshopScanner.defaultWorkshopRoots(homeDirectory: context.homeDirectory),
            assetsPaths: WorkshopScanner.defaultAssetsPaths(homeDirectory: context.homeDirectory),
            additionalWorkshopRoots: config.customWorkshopPaths,
            additionalAssetsPaths: config.assetsPath.map { [$0] } ?? []
        )

        // 1. Explicit lock-screen wallpaper override (ScreenSaverDefaults / UserDefaults / config.json).
        if let explicitID = resolveExplicitLockScreenWallpaperID(rawConfigDictionary: context.rawConfigDictionary) {
            if let ref = config.activeWallpapersByDisplay.values.first(where: { $0.wallpaperID == explicitID }),
               let dir = ref.directoryURL,
               let item = try? scanner.scanItem(at: dir) {
                return item
            }
            let scanned = scanner.scan()
            if let match = scanned.first(where: { $0.id == explicitID }) {
                return match
            }
        }

        // 2. Primary display's active wallpaper from config.json.
        let mainDisplayKey = String(CGMainDisplayID())
        let preferredRef: ActiveWallpaperReference? =
            config.activeWallpapersByDisplay[mainDisplayKey]
            ?? config.activeWallpapersByDisplay.sorted(by: { $0.key < $1.key }).first?.value

        if let preferredRef {
            if let dir = preferredRef.directoryURL,
               let item = try? scanner.scanItem(at: dir) {
                return item
            }
            let scanned = scanner.scan()
            if let match = scanned.first(where: { $0.id == preferredRef.wallpaperID }) {
                return match
            }
        }

        // 3. Fallback to first available wallpaper in Kabe Workshops (preferring native scene/video).
        let scanned = scanner.scan()
        if let nativeItem = scanned.first(where: { $0.project.type == .scene || $0.project.type == .video }) {
            return nativeItem
        }
        return scanned.first
    }

    // MARK: - Loading & Rendering

    private func reloadWallpaperAfterConfigurationChange() {
        teardownActiveRenderer(keepBackdrop: true)
        if !isTornDownForStop {
            loadConfiguredWallpaper()
        }
    }

    private func loadConfiguredWallpaper() {
        let context = loadKabeContext()
        guard let item = resolveTargetWallpaper(context: context) else {
            backdropView.showWatermark()
            return
        }

        loadedWallpaperID = item.id
        let policy = context.configuration.powerPolicy
        let targetFPS = isPreview ? 30 : min(60, max(1, policy.targetFPS))

        switch item.project.type {
        case .scene:
            // Show preview immediately while Metal shaders & textures prepare asynchronously.
            if let previewURL = item.previewURL {
                backdropView.showPreviewImage(at: previewURL)
            } else {
                backdropView.showWatermark(subtitle: "Loading \(item.project.title.isEmpty ? "scene" : item.project.title)…")
            }
            loadSceneWallpaper(item: item, config: context.configuration, targetFPS: targetFPS)

        case .video:
            loadVideoWallpaper(item: item, targetFPS: targetFPS)

        case .web, .application, .unknown:
            // Never launch WKWebView inside sandboxed WallpaperLegacyExtension; render preview cleanly.
            let title = item.project.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let caption = title.isEmpty ? "Web wallpaper preview" : "\(title) · Preview"
            backdropView.showPreviewImage(at: item.previewURL, caption: caption)
        }
    }

    private func loadSceneWallpaper(item: WorkshopItem, config: KabeConfiguration, targetFPS: Int) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            backdropView.showPreviewImage(at: item.previewURL, caption: "Metal graphics unavailable")
            return
        }

        let directoryURL = item.directoryURL
        let assetsPath = config.assetsPath
        let sceneFile = item.project.file
        let defaults = UserPropertySet(project: item.project).effectiveValues
        let overrides = config.propertyOverrides(for: item.id)
        let effectiveProperties = defaults.merging(overrides) { _, new in new }
        let resolutionScale = config.powerPolicy.resolutionScale
        let previewMode = isPreview

        let task = Task { @MainActor [weak self] in
            do {
                let vfs = try await Task.detached(priority: .userInitiated) {
                    try WallpaperResourceProvider.directory(directoryURL).makeRuntimeVFS(assetsPath: assetsPath)
                }.value
                try Task.checkCancellation()

                let renderer = try await SceneRenderer(
                    vfs: vfs,
                    scenePath: sceneFile,
                    device: device,
                    soundEnabled: false,
                    userProperties: effectiveProperties
                )
                try Task.checkCancellation()

                guard let self, !self.isTornDownForStop, self.window != nil else {
                    renderer.teardown()
                    return
                }

                renderer.setMuted(true)
                renderer.setResolutionScale(previewMode ? min(resolutionScale, 0.75) : resolutionScale)

                let mtkView = LockScreenSceneView(
                    frame: self.bounds,
                    device: device,
                    commandQueue: commandQueue,
                    sceneRenderer: renderer,
                    targetFPS: targetFPS,
                    resolutionScale: resolutionScale,
                    isPreview: previewMode
                )
                mtkView.autoresizingMask = [.width, .height]
                self.addSubview(mtkView)
                self.sceneView = mtkView
                mtkView.setRenderingPaused(false)
            } catch is CancellationError {
                return
            } catch {
                Self.log.error("Failed to load lock-screen scene wallpaper \(item.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if let self, !self.isTornDownForStop {
                    self.backdropView.showPreviewImage(at: item.previewURL)
                }
            }
        }
        lifecycle.setLoadTask(task)
    }

    private func loadVideoWallpaper(item: WorkshopItem, targetFPS: Int) {
        let rawFile = item.project.file.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawFile.isEmpty, let normalized = VFSPath.strictNormalize(rawFile) else {
            backdropView.showPreviewImage(at: item.previewURL)
            return
        }

        let videoConfig = VideoPlaybackConfig(
            loop: true,
            playbackRate: 1.0,
            volume: 0.0,
            isMuted: true,
            scalingMode: .fill,
            preferredColorSpace: .automatic,
            maxFPS: targetFPS
        )
        let renderer = VideoDesktopRenderer(frame: bounds, configuration: videoConfig)
        renderer.setMuted(true)
        renderer.setTargetFPS(targetFPS)

        let resourceProvider = WallpaperResourceProvider.directory(item.directoryURL)
        do {
            if let fileURL = resourceProvider.fileURL(for: normalized) {
                try renderer.load(url: fileURL, autoPlay: true)
            } else {
                let data = try resourceProvider.readData(normalized)
                try renderer.load(
                    data: data,
                    fileExtension: (normalized as NSString).pathExtension,
                    autoPlay: true
                )
            }
            renderer.view.frame = bounds
            renderer.view.autoresizingMask = [.width, .height]
            addSubview(renderer.view)
            videoRenderer = renderer
        } catch {
            Self.log.error("Failed to load lock-screen video wallpaper \(item.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            renderer.controller.stop()
            renderer.teardown()
            backdropView.showPreviewImage(at: item.previewURL)
        }
    }
}
