import AppKit
import Foundation
import KabeCore
import KabeWeb
@preconcurrency import QuartzCore

@MainActor
public final class WebDesktopRenderer: DesktopSurfaceRenderer {
    public let engine: WebWallpaperEngine
    private let telemetry: TelemetryCollector?

    public var view: NSView { engine.webView }
    public private(set) var targetFPS = 60

    public init(engine: WebWallpaperEngine, telemetry: TelemetryCollector? = nil) {
        self.engine = engine
        self.telemetry = telemetry
        if let telemetry {
            engine.onFramesRendered = { frames, elapsedMs in
                let now = CACurrentMediaTime()
                let perFrameMs = elapsedMs / Double(max(1, frames))
                let stepSeconds = (elapsedMs / 1000.0) / Double(max(1, frames))
                for i in 0..<frames {
                    let ts = now - stepSeconds * Double(frames - 1 - i)
                    telemetry.recordFrame(durationMilliseconds: perFrameMs, timestamp: ts)
                }
            }
        }
    }

    public convenience init(frame: CGRect = .zero, vfs: any VirtualFileSystem, telemetry: TelemetryCollector? = nil) {
        self.init(engine: WebWallpaperEngine(frame: frame, vfs: vfs), telemetry: telemetry)
    }

    public convenience init(frame: CGRect = .zero, directoryURL: URL, telemetry: TelemetryCollector? = nil) throws {
        self.init(engine: try WebWallpaperEngine(frame: frame, directoryURL: directoryURL), telemetry: telemetry)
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
