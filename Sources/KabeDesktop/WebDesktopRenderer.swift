import AppKit
import Foundation
import KabeCore
import KabeWeb

@MainActor
public final class WebDesktopRenderer: DesktopSurfaceRenderer {
    public let engine: WebWallpaperEngine

    public var view: NSView { engine.webView }
    public private(set) var targetFPS = 60

    public init(engine: WebWallpaperEngine) {
        self.engine = engine
    }

    public convenience init(frame: CGRect = .zero, vfs: any VirtualFileSystem) {
        self.init(engine: WebWallpaperEngine(frame: frame, vfs: vfs))
    }

    public convenience init(frame: CGRect = .zero, directoryURL: URL) throws {
        self.init(engine: try WebWallpaperEngine(frame: frame, directoryURL: directoryURL))
    }

    @discardableResult
    public func load(filePath: String = KabeLocalSchemeHandler.defaultEntryFile) throws -> URL {
        try engine.load(filePath: filePath)
    }

    @discardableResult
    public func loadWallpaper(project: WallpaperProject) throws -> URL {
        try engine.loadWallpaper(project: project)
    }

    public func setPaused(_ paused: Bool) {
        engine.setPaused(paused)
    }

    public func setTargetFPS(_ fps: Int) {
        targetFPS = max(0, fps)
        let rateLimit = targetFPS > 0 ? targetFPS : 30
        engine.audioSpectrumFrameRateLimit = rateLimit
        engine.pointerFrameRateLimit = rateLimit
        try? engine.applyGeneralProperties(fps: targetFPS)
    }

    public func updateUserProperties(_ properties: [String: UserPropertyValue]) {
        try? engine.updateUserProperties(properties)
    }

    public func updatePointer(normalized: CGPoint, leftDown: Bool) {
        engine.updatePointer(normalized: normalized, leftDown: leftDown)
    }

    public func updatePointer(event: NormalizedPointerEvent) {
        if event.kind == .scrollWheel {
            engine.sendWheelEvent(normalized: event.normalizedPoint, deltaX: event.scrollDeltaX, deltaY: event.scrollDeltaY)
        } else {
            engine.updatePointer(normalized: event.normalizedPoint, leftDown: event.leftDown)
        }
    }

    public func updateAudioSpectrum(_ spectrum: AudioSpectrumSnapshot) {
        engine.pushAudioSpectrum(spectrum)
    }

    public func setMuted(_ muted: Bool) {
        engine.setMuted(muted)
    }

    public func teardown() {
        engine.teardown()
    }
}
