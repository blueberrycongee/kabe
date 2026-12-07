import AppKit
import Foundation
import KabeCore

/// Common surface contract implemented by video, web, and scene renderers.
/// All methods are main-actor because they manipulate AppKit/Metal/WebKit view state.
@MainActor
public protocol DesktopSurfaceRenderer: AnyObject {
    var view: NSView { get }

    func setPaused(_ paused: Bool)
    func setTargetFPS(_ fps: Int)
    func setResolutionScale(_ scale: Float)
    func updateUserProperties(_ properties: [String: UserPropertyValue])
    func updatePointer(normalized: CGPoint, leftDown: Bool)
    func updateAudioSpectrum(_ spectrum: AudioSpectrumSnapshot)
    func setMuted(_ muted: Bool)
    func teardown()
}

extension DesktopSurfaceRenderer {
    public func setResolutionScale(_ scale: Float) {}

    public func updatePointer(event: NormalizedPointerEvent) {
        updatePointer(normalized: event.normalizedPoint, leftDown: event.leftDown)
    }
}

public enum DesktopRendererFactoryError: Error, Sendable, Equatable {
    case sceneRendererUnavailable
    case unsupportedWallpaperType(WallpaperType)
}

public typealias SceneRendererCreation = @MainActor (
    WallpaperProject,
    DisplayDescriptor,
    WallpaperResourceProvider
) async throws -> any DesktopSurfaceRenderer

/// Allows a caller to substitute the scene surface without changing window management.
@MainActor
public final class SceneSurfaceRendererFactory {
    private var creation: SceneRendererCreation?

    public init(creation: SceneRendererCreation? = nil) {
        self.creation = creation
    }

    public func registerSceneRenderer(_ creation: SceneRendererCreation?) {
        self.creation = creation
    }

    public var hasSceneRenderer: Bool {
        creation != nil
    }

    public func makeRenderer(
        project: WallpaperProject,
        display: DisplayDescriptor,
        resourceProvider: WallpaperResourceProvider
    ) async throws -> any DesktopSurfaceRenderer {
        guard let creation else { throw DesktopRendererFactoryError.sceneRendererUnavailable }
        return try await creation(project, display, resourceProvider)
    }
}

/// Uniform resource representation for wallpapers backed either by a real directory or a VFS
/// (PKG/MPKG composite mount). It intentionally exposes data reads rather than file URLs so VFS
/// wallpapers do not need unsafe temporary extraction for HTML/resources.
public enum WallpaperResourceProvider: Sendable {
    case directory(URL)
    case vfs(any VirtualFileSystem)

    public func exists(_ path: String) -> Bool {
        switch self {
        case .directory(let url):
            let normalized = VFSPath.normalize(path)
            return FileManager.default.fileExists(atPath: url.appendingPathComponent(normalized).path(percentEncoded: false))
        case .vfs(let vfs):
            return vfs.exists(path)
        }
    }

    public func readData(_ path: String) throws -> Data {
        switch self {
        case .directory(let url):
            guard let normalized = VFSPath.strictNormalize(path) else {
                throw KabeError.invalidFormat("Unsafe wallpaper resource path: \(path)")
            }
            return try Data(contentsOf: url.appendingPathComponent(normalized), options: .mappedIfSafe)
        case .vfs(let vfs):
            return try vfs.readData(path)
        }
    }

    public var directoryURL: URL? {
        switch self {
        case .directory(let url): return url
        case .vfs: return nil
        }
    }

    public func fileURL(for path: String) -> URL? {
        switch self {
        case .directory(let url):
            guard let normalized = VFSPath.strictNormalize(path) else { return nil }
            return url.appendingPathComponent(normalized)
        case .vfs:
            return nil
        }
    }

    public func makeVirtualFileSystem() throws -> any VirtualFileSystem {
        switch self {
        case .directory(let url):
            return CompositeVFS(mounts: [try DirectoryVFSMount(rootURL: url)])
        case .vfs(let vfs):
            return vfs
        }
    }
}
