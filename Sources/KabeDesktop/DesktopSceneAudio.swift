import Foundation
import KabeAudio
import KabeCore
import KabeScene
import KabeShader
import OSLog

/// SceneRenderer exposes an init-time sound switch, but no transport controls. Keep
/// engines display-local so one monitor can sleep or mute independently of the others.
@MainActor
final class DesktopSceneAudio {
    private struct Layer: Sendable {
        let engine: SceneSoundEngine
        let visibility: [SceneBoundValue<Bool>]
        let volume: SceneBoundValue<Float>?
    }

    private var layers: [Layer] = []
    private var properties: [String: UserPropertyValue]
    private var paused = true

    private init(layers: [Layer], properties: [String: UserPropertyValue]) {
        self.layers = layers
        self.properties = properties
    }

    static func load(
        document: SceneDocument,
        vfs: any VirtualFileSystem,
        properties: [String: UserPropertyValue]
    ) async throws -> DesktopSceneAudio {
        let layers = try await Task.detached(priority: .userInitiated) {
            try Self.buildLayers(document: document, vfs: vfs)
        }.value
        return DesktopSceneAudio(layers: layers, properties: properties)
    }

    init(document: SceneDocument, vfs: any VirtualFileSystem, properties: [String: UserPropertyValue]) throws {
        self.properties = properties
        self.layers = try Self.buildLayers(document: document, vfs: vfs)
    }

    private nonisolated static func buildLayers(document: SceneDocument, vfs: any VirtualFileSystem) throws -> [Layer] {
        var result: [Layer] = []
        let byID = Dictionary(uniqueKeysWithValues: document.objects.map { ($0.id, $0) })
        for layer in document.objects where layer.kind == .sound {
            let fields = layer.fields
            guard let sound = try fields.bound("sound", as: ShaderValue.self)?.value else { continue }
            let mode: SceneSoundPlaybackMode
            switch try fields.bound("playbackmode", as: String.self)?.value {
            case "single": mode = .single
            case "random":
                mode = try .random(minimumInterval: fields.bound("mintime", as: Double.self)?.value ?? 1,
                                   maximumInterval: fields.bound("maxtime", as: Double.self)?.value ?? 5)
            default: mode = .loop
            }
            let engine = SceneSoundEngine()
            let tracks: [ShaderValue] = if case .array(let entries) = sound { entries } else { [sound] }
            for (index, track) in tracks.enumerated() {
                let path: String?, gain: Float
                if case .object(let entry) = track {
                    path = try entry.bound("file", as: String.self)?.value
                    gain = try entry.bound("volume", as: Float.self)?.value ?? 1
                } else {
                    path = String.decodeSceneValue(track)
                    gain = 1
                }
                guard let path else { continue }
                try engine.loadTrack(id: String(index), data: vfs.readData(path),
                                     fileExtension: (path as NSString).pathExtension, mode: mode, volume: gain)
            }
            var visibility = try [fields.bound("playing", as: Bool.self)].compactMap { $0 }
            var current: SceneObject? = layer
            var visited = Set<Int>()
            while let node = current, visited.insert(node.id).inserted {
                if let flag = try node.fields.bound("visible", as: Bool.self) { visibility.append(flag) }
                current = node.fields["parent"].flatMap(Int.decodeSceneValue).flatMap { byID[$0] }
            }
            result.append(try Layer(engine: engine, visibility: visibility, volume: fields.bound("volume", as: Float.self)))
        }
        return result
    }

    func setPaused(_ value: Bool) { paused = value; synchronize() }
    func setMuted(_ muted: Bool) { for layer in layers { layer.engine.isMuted = muted } }
    func updateProperties(_ changes: [String: UserPropertyValue]) {
        guard !layers.isEmpty else { return }
        properties.merge(changes) { _, new in new }
        synchronize()
    }

    private func synchronize() {
        for layer in layers {
            let audible = !paused && layer.visibility.allSatisfy { flag in
                if case .bool(let value) = flag.user.flatMap({ properties[$0] }) { return value }
                return flag.value
            }
            if let gain = layer.volume {
                if case .number(let value) = gain.user.flatMap({ properties[$0] }) {
                    layer.engine.masterVolume = Float(value)
                } else {
                    layer.engine.masterVolume = gain.value
                }
            }
            if audible && layer.engine.currentState != .playing {
                do { try layer.engine.play() } catch {
                    Logger(subsystem: "dev.blueberrycongee.kabe", category: "audio")
                        .error("Scene audio unavailable: \(error.localizedDescription, privacy: .public)")
                }
            } else if !audible && layer.engine.currentState == .playing {
                layer.engine.pause()
            }
        }
    }
}
