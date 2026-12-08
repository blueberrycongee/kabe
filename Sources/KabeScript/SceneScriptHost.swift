import Foundation
import KabeCore
import simd

/// A Sendable value passed between Swift and Wallpaper Engine SceneScript property bindings.
public enum ScriptValue: Sendable, Equatable, Codable {
    case number(Double)
    case bool(Bool)
    case string(String)
    case vec2(Double, Double)
    case vec3(Double, Double, Double)
    case vec4(Double, Double, Double, Double)
    case null
    case array([ScriptValue])
    case object([String: ScriptValue])

    public init(_ value: UserPropertyValue) {
        switch value {
        case .bool(let b):
            self = .bool(b)
        case .number(let n):
            self = .number(n)
        case .color(let r, let g, let b):
            self = .vec3(r, g, b)
        case .string(let s):
            self = .string(s)
        }
    }

    public init(_ vector: SIMD2<Float>) {
        self = .vec2(Double(vector.x), Double(vector.y))
    }

    public init(_ vector: SIMD2<Double>) {
        self = .vec2(vector.x, vector.y)
    }

    public init(_ vector: SIMD3<Float>) {
        self = .vec3(Double(vector.x), Double(vector.y), Double(vector.z))
    }

    public init(_ vector: SIMD3<Double>) {
        self = .vec3(vector.x, vector.y, vector.z)
    }

    public init(_ vector: SIMD4<Float>) {
        self = .vec4(Double(vector.x), Double(vector.y), Double(vector.z), Double(vector.w))
    }

    public init(_ vector: SIMD4<Double>) {
        self = .vec4(vector.x, vector.y, vector.z, vector.w)
    }

    public var numberValue: Double? {
        guard case .number(let value) = self else { return nil }
        return value
    }

    public var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var vec2Value: SIMD2<Double>? {
        guard case .vec2(let x, let y) = self else { return nil }
        return SIMD2<Double>(x, y)
    }

    public var vec3Value: SIMD3<Double>? {
        guard case .vec3(let x, let y, let z) = self else { return nil }
        return SIMD3<Double>(x, y, z)
    }

    public var vec4Value: SIMD4<Double>? {
        guard case .vec4(let x, let y, let z, let w) = self else { return nil }
        return SIMD4<Double>(x, y, z, w)
    }

    public var float2Value: SIMD2<Float>? {
        guard let v = vec2Value else { return nil }
        return SIMD2<Float>(Float(v.x), Float(v.y))
    }

    public var float3Value: SIMD3<Float>? {
        guard let v = vec3Value else { return nil }
        return SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z))
    }

    public var float4Value: SIMD4<Float>? {
        guard let v = vec4Value else { return nil }
        return SIMD4<Float>(Float(v.x), Float(v.y), Float(v.z), Float(v.w))
    }
}

/// Storage scope for SceneScript `localStorage`.
public enum ScriptStorageLocation: Int, Sendable, Codable, Equatable {
    case global = 0
    case screen = 1
}

/// Optional persistence backend for SceneScript `localStorage`.
public protocol ScriptLocalStorageBackend: Sendable {
    func getValue(forKey key: String, location: ScriptStorageLocation) -> ScriptValue?
    func setValue(_ value: ScriptValue, forKey key: String, location: ScriptStorageLocation)
    func removeValue(forKey key: String, location: ScriptStorageLocation)
    func clear(location: ScriptStorageLocation?)
}

/// Severity of a log message emitted by SceneScript (`console` or runtime exceptions).
public enum ScriptLogLevel: String, Sendable, Codable, Equatable {
    case info
    case warning
    case error
}

/// A structured log message captured from a SceneScript context.
public struct ScriptLogMessage: Sendable, Equatable {
    public var level: ScriptLogLevel
    public var message: String
    public var scriptID: String?
    public var timestamp: TimeInterval

    public init(
        level: ScriptLogLevel,
        message: String,
        scriptID: String? = nil,
        timestamp: TimeInterval = 0
    ) {
        self.level = level
        self.message = message
        self.scriptID = scriptID
        self.timestamp = timestamp
    }
}

/// Live cursor/input state exposed via the global `input` object in SceneScript.
public struct ScriptInputState: Sendable, Equatable {
    public var cursorWorldPosition: SIMD3<Double>
    public var cursorScreenPosition: SIMD2<Double>
    public var cursorLeftDown: Bool
    public var cursorRightDown: Bool
    public var cursorMiddleDown: Bool

    public static let zero = ScriptInputState()

    public init(
        cursorWorldPosition: SIMD3<Double> = .zero,
        cursorScreenPosition: SIMD2<Double> = .zero,
        cursorLeftDown: Bool = false,
        cursorRightDown: Bool = false,
        cursorMiddleDown: Bool = false
    ) {
        self.cursorWorldPosition = cursorWorldPosition
        self.cursorScreenPosition = cursorScreenPosition
        self.cursorLeftDown = cursorLeftDown
        self.cursorRightDown = cursorRightDown
        self.cursorMiddleDown = cursorMiddleDown
    }
}

/// Scene-level state exposed via `thisScene` in SceneScript.
public struct ScriptSceneState: Sendable, Equatable {
    public var fov: Double
    public var nearZ: Double
    public var farZ: Double
    public var clearEnabled: Bool
    public var clearColor: SIMD3<Double>
    public var ambientColor: SIMD3<Double>
    public var skylightColor: SIMD3<Double>
    public var bloom: Bool
    public var bloomStrength: Double
    public var bloomThreshold: Double
    public var cameraShake: Bool
    public var cameraShakeAmplitude: Double
    public var cameraShakeSpeed: Double
    public var cameraShakeRoughness: Double
    public var cameraParallax: Bool
    public var cameraParallaxAmount: Double
    public var cameraParallaxDelay: Double
    public var cameraParallaxMouseInfluence: Double
    public var ortho: Bool
    public var cameraEye: SIMD3<Double>
    public var cameraCenter: SIMD3<Double>
    public var cameraUp: SIMD3<Double>

    public static let `default` = ScriptSceneState()

    public init(
        fov: Double = 50.0,
        nearZ: Double = 0.01,
        farZ: Double = 10000.0,
        clearEnabled: Bool = true,
        clearColor: SIMD3<Double> = .zero,
        ambientColor: SIMD3<Double> = SIMD3<Double>(0.2, 0.2, 0.2),
        skylightColor: SIMD3<Double> = SIMD3<Double>(0.3, 0.3, 0.3),
        bloom: Bool = false,
        bloomStrength: Double = 2.0,
        bloomThreshold: Double = 0.65,
        cameraShake: Bool = false,
        cameraShakeAmplitude: Double = 0.5,
        cameraShakeSpeed: Double = 1.0,
        cameraShakeRoughness: Double = 1.0,
        cameraParallax: Bool = false,
        cameraParallaxAmount: Double = 0.5,
        cameraParallaxDelay: Double = 0.1,
        cameraParallaxMouseInfluence: Double = 0.5,
        ortho: Bool = true,
        cameraEye: SIMD3<Double> = SIMD3<Double>(0, 0, 1),
        cameraCenter: SIMD3<Double> = .zero,
        cameraUp: SIMD3<Double> = SIMD3<Double>(0, 1, 0)
    ) {
        self.fov = fov
        self.nearZ = nearZ
        self.farZ = farZ
        self.clearEnabled = clearEnabled
        self.clearColor = clearColor
        self.ambientColor = ambientColor
        self.skylightColor = skylightColor
        self.bloom = bloom
        self.bloomStrength = bloomStrength
        self.bloomThreshold = bloomThreshold
        self.cameraShake = cameraShake
        self.cameraShakeAmplitude = cameraShakeAmplitude
        self.cameraShakeSpeed = cameraShakeSpeed
        self.cameraShakeRoughness = cameraShakeRoughness
        self.cameraParallax = cameraParallax
        self.cameraParallaxAmount = cameraParallaxAmount
        self.cameraParallaxDelay = cameraParallaxDelay
        self.cameraParallaxMouseInfluence = cameraParallaxMouseInfluence
        self.ortho = ortho
        self.cameraEye = cameraEye
        self.cameraCenter = cameraCenter
        self.cameraUp = cameraUp
    }
}

/// Media playback and metadata state for SceneScript media integration.
public struct ScriptMediaState: Sendable, Equatable {
    public enum PlaybackStatus: Int, Sendable, Codable, Equatable {
        case stopped = 0
        case playing = 1
        case paused = 2
    }

    public var enabled: Bool
    public var status: PlaybackStatus
    public var title: String
    public var artist: String
    public var subTitle: String
    public var albumTitle: String
    public var albumArtist: String
    public var genres: String
    public var contentType: String
    public var hasThumbnail: Bool
    public var primaryColor: SIMD3<Double>
    public var secondaryColor: SIMD3<Double>
    public var tertiaryColor: SIMD3<Double>
    public var textColor: SIMD3<Double>
    public var highContrastColor: SIMD3<Double>

    public static let empty = ScriptMediaState()

    public init(
        enabled: Bool = false,
        status: PlaybackStatus = .stopped,
        title: String = "",
        artist: String = "",
        subTitle: String = "",
        albumTitle: String = "",
        albumArtist: String = "",
        genres: String = "",
        contentType: String = "",
        hasThumbnail: Bool = false,
        primaryColor: SIMD3<Double> = .zero,
        secondaryColor: SIMD3<Double> = .zero,
        tertiaryColor: SIMD3<Double> = .zero,
        textColor: SIMD3<Double> = SIMD3<Double>(1, 1, 1),
        highContrastColor: SIMD3<Double> = SIMD3<Double>(1, 1, 1)
    ) {
        self.enabled = enabled
        self.status = status
        self.title = title
        self.artist = artist
        self.subTitle = subTitle
        self.albumTitle = albumTitle
        self.albumArtist = albumArtist
        self.genres = genres
        self.contentType = contentType
        self.hasThumbnail = hasThumbnail
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.tertiaryColor = tertiaryColor
        self.textColor = textColor
        self.highContrastColor = highContrastColor
    }
}

/// Cursor event payload passed to `cursorMove`, `cursorDown`, `cursorUp`, `cursorClick`, `cursorEnter`, and `cursorLeave`.
public struct ScriptCursorEvent: Sendable, Equatable {
    public var worldPosition: SIMD3<Double>
    public var screenPosition: SIMD2<Double>
    public var button: Int

    public init(
        worldPosition: SIMD3<Double> = .zero,
        screenPosition: SIMD2<Double> = .zero,
        button: Int = 0
    ) {
        self.worldPosition = worldPosition
        self.screenPosition = screenPosition
        self.button = button
    }
}

/// Media playback event payload passed to `mediaStatusChanged`.
public struct ScriptMediaStatusEvent: Sendable, Equatable {
    public var enabled: Bool
    public var state: ScriptMediaState.PlaybackStatus

    public init(enabled: Bool = true, state: ScriptMediaState.PlaybackStatus = .stopped) {
        self.enabled = enabled
        self.state = state
    }
}

/// Media metadata event payload passed to `mediaPropertiesChanged`.
public struct ScriptMediaPropertiesEvent: Sendable, Equatable {
    public var title: String
    public var artist: String
    public var subTitle: String
    public var albumTitle: String
    public var albumArtist: String
    public var genres: String
    public var contentType: String

    public init(
        title: String = "",
        artist: String = "",
        subTitle: String = "",
        albumTitle: String = "",
        albumArtist: String = "",
        genres: String = "",
        contentType: String = ""
    ) {
        self.title = title
        self.artist = artist
        self.subTitle = subTitle
        self.albumTitle = albumTitle
        self.albumArtist = albumArtist
        self.genres = genres
        self.contentType = contentType
    }

    public init(from state: ScriptMediaState) {
        self.title = state.title
        self.artist = state.artist
        self.subTitle = state.subTitle
        self.albumTitle = state.albumTitle
        self.albumArtist = state.albumArtist
        self.genres = state.genres
        self.contentType = state.contentType
    }
}

/// Media thumbnail/palette event payload passed to `mediaThumbnailChanged`.
public struct ScriptMediaThumbnailEvent: Sendable, Equatable {
    public var hasThumbnail: Bool
    public var primaryColor: SIMD3<Double>
    public var secondaryColor: SIMD3<Double>
    public var tertiaryColor: SIMD3<Double>
    public var textColor: SIMD3<Double>
    public var highContrastColor: SIMD3<Double>

    public init(
        hasThumbnail: Bool = false,
        primaryColor: SIMD3<Double> = .zero,
        secondaryColor: SIMD3<Double> = .zero,
        tertiaryColor: SIMD3<Double> = .zero,
        textColor: SIMD3<Double> = SIMD3<Double>(1, 1, 1),
        highContrastColor: SIMD3<Double> = SIMD3<Double>(1, 1, 1)
    ) {
        self.hasThumbnail = hasThumbnail
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.tertiaryColor = tertiaryColor
        self.textColor = textColor
        self.highContrastColor = highContrastColor
    }

    public init(from state: ScriptMediaState) {
        self.hasThumbnail = state.hasThumbnail
        self.primaryColor = state.primaryColor
        self.secondaryColor = state.secondaryColor
        self.tertiaryColor = state.tertiaryColor
        self.textColor = state.textColor
        self.highContrastColor = state.highContrastColor
    }
}

/// Proxy representing a video texture attached to a layer (`layer.getVideoTexture()`).
public protocol ScriptVideoTextureProxy: AnyObject, Sendable {
    var duration: Double { get }
    var rate: Double { get set }
    var volume: Double { get set }

    func getCurrentTime() -> Double
    func setCurrentTime(_ seconds: Double)
    func isPlaying() -> Bool
    func play()
    func pause()
    func stop()
}

/// Proxy representing an animation track on a layer (`layer.getAnimation(name)`).
public protocol ScriptAnimationProxy: AnyObject, Sendable {
    var name: String { get }
    var frame: Double { get set }
    var frameCount: Int { get }
    var rate: Double { get set }
    var blend: Double { get set }
    var isPlaying: Bool { get }

    func play()
    func pause()
    func stop()
}

public extension ScriptAnimationProxy {
    var blend: Double {
        get { 1.0 }
        set {}
    }
}

/// Proxy representing a post-processing / layer effect (`layer.getEffect(name)`, `thisEffect`).
public protocol ScriptEffectProxy: AnyObject, Sendable {
    var name: String { get }
    var visible: Bool { get set }
    var alpha: Double { get set }

    func getProperty(_ key: String) -> ScriptValue
    func setProperty(_ key: String, value: ScriptValue)
}

public extension ScriptEffectProxy {
    var alpha: Double {
        get { 1.0 }
        set {}
    }
    func getProperty(_ key: String) -> ScriptValue { .null }
    func setProperty(_ key: String, value: ScriptValue) {}
}

/// Proxy representing a scene layer (`thisLayer`, `thisScene.getLayer(name)`).
public protocol ScriptLayerProxy: AnyObject, Sendable {
    var id: Int { get }
    var name: String { get }
    var origin: SIMD3<Double> { get set }
    var scale: SIMD3<Double> { get set }
    var angles: SIMD3<Double> { get set }
    var size: SIMD2<Double> { get set }
    var visible: Bool { get set }
    var alpha: Double { get set }
    var color: SIMD3<Double> { get set }
    var parallaxDepth: SIMD2<Double> { get set }
    var text: String? { get set }
    var volume: Double { get set }
    var isPlaying: Bool { get }

    func play()
    func pause()
    func stop()

    func getParent() -> (any ScriptLayerProxy)?
    func getEffect(named name: String) -> (any ScriptEffectProxy)?
    func getEffect(at index: Int) -> (any ScriptEffectProxy)?
    var effectCount: Int { get }

    func getAnimation(named name: String) -> (any ScriptAnimationProxy)?
    func getAnimation(at index: Int) -> (any ScriptAnimationProxy)?
    var animationCount: Int { get }
    func getTextureAnimation() -> (any ScriptAnimationProxy)?
    func getVideoTexture() -> (any ScriptVideoTextureProxy)?

    func getProperty(_ key: String) -> ScriptValue
    func setProperty(_ key: String, value: ScriptValue)
}

public extension ScriptLayerProxy {
    var text: String? {
        get { nil }
        set {}
    }
    var volume: Double {
        get { 1.0 }
        set {}
    }
    var isPlaying: Bool { false }
    func play() {}
    func pause() {}
    func stop() {}
    func getParent() -> (any ScriptLayerProxy)? { nil }
    func setParent(_ parent: (any ScriptLayerProxy)?) {}
    func getChildren() -> [any ScriptLayerProxy] { [] }
    func getEffect(named name: String) -> (any ScriptEffectProxy)? { nil }
    func getEffect(at index: Int) -> (any ScriptEffectProxy)? { nil }
    var effectCount: Int { 0 }
    func getAnimation(named name: String) -> (any ScriptAnimationProxy)? { nil }
    func getAnimation(at index: Int) -> (any ScriptAnimationProxy)? { nil }
    var animationCount: Int { 0 }
    func getTextureAnimation() -> (any ScriptAnimationProxy)? { nil }
    func getVideoTexture() -> (any ScriptVideoTextureProxy)? { nil }
    func getProperty(_ key: String) -> ScriptValue { .null }
    func setProperty(_ key: String, value: ScriptValue) {}
}

/// Decoupled host protocol allowing `KabeScene` (or test harnesses) to back SceneScript without circular dependencies.
public protocol SceneScriptHost: AnyObject, Sendable {
    func sceneState() -> ScriptSceneState
    func updateSceneState(_ state: ScriptSceneState)

    func inputState() -> ScriptInputState
    func mediaState() -> ScriptMediaState

    var layerCount: Int { get }
    func layer(named name: String) -> (any ScriptLayerProxy)?
    func layer(at index: Int) -> (any ScriptLayerProxy)?
    func allLayerNames() -> [String]

    func userPropertiesSnapshot() -> [String: UserPropertyValue]

    /// Creates a dynamic image layer from a Wallpaper Engine image/model JSON. Optional;
    /// hosts that cannot mutate topology may return nil.
    func createLayer(path: String) -> (any ScriptLayerProxy)?
    /// Creates a dynamic layer from a cloned/customized initial layer config object.
    func createLayer(config: [String: ScriptValue]) -> (any ScriptLayerProxy)?
    /// Returns a fresh copy of the initial scene.json configuration for a layer by name.
    func initialLayerConfig(named name: String) -> ScriptValue
    /// Returns a fresh copy of the initial scene.json configuration for a layer by index.
    func initialLayerConfig(at index: Int) -> ScriptValue
    /// Records an asset path registered via `engine.registerAsset(path)`.
    func registerAsset(_ path: String)
    /// Resolves a Wallpaper Engine asset path, rewriting `<category>/<rest>` to `<category>/workshop/<workshopID>/<rest>` when needed.
    func resolveAssetPath(_ path: String, workshopID: String?) -> String
    /// Moves an existing layer to a scene draw-order index. Optional no-op for static hosts.
    func sortLayer(_ layer: any ScriptLayerProxy, index: Int)
    /// Removes a dynamically created layer. Optional no-op for static hosts.
    func destroyLayer(_ layer: any ScriptLayerProxy)
}

public extension SceneScriptHost {
    func inputState() -> ScriptInputState { .zero }
    func mediaState() -> ScriptMediaState { .empty }
    var layerCount: Int { 0 }
    func layer(at index: Int) -> (any ScriptLayerProxy)? { nil }
    func allLayerNames() -> [String] { [] }
    func userPropertiesSnapshot() -> [String: UserPropertyValue] { [:] }
    func createLayer(path: String) -> (any ScriptLayerProxy)? { nil }
    func createLayer(config: [String: ScriptValue]) -> (any ScriptLayerProxy)? { nil }
    func initialLayerConfig(named name: String) -> ScriptValue { .null }
    func initialLayerConfig(at index: Int) -> ScriptValue { .null }
    func registerAsset(_ path: String) {}
    func resolveAssetPath(_ path: String, workshopID: String?) -> String { path }
    func sortLayer(_ layer: any ScriptLayerProxy, index: Int) {}
    func destroyLayer(_ layer: any ScriptLayerProxy) {}
}
