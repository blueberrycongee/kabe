import Foundation
import KabeCore
import KabeScript
import KabeShader
import KabeVideo
import Synchronization

final class SceneBag: Sendable {
    private static let transformAndAppearanceKeys: Set<String> = [
        "origin", "scale", "angles", "alpha", "color", "visible",
        "parallaxDepth", "parallaxdepth", "size", "alignment",
        "volume", "playing", "frame", "framecount",
    ]

    private struct State {
        var fields: SceneFields
        var revision: UInt64 = 0
        var assetRevision: UInt64 = 0
        var topologyRevision: UInt64 = 0
    }
    private let storage: Mutex<State>
    init(_ fields: SceneFields) { storage = Mutex(State(fields: fields)) }
    var fields: SceneFields { storage.withLock { $0.fields } }
    var revision: UInt64 { storage.withLock { $0.revision } }
    var assetRevision: UInt64 { storage.withLock { $0.assetRevision } }
    func snapshot() -> (fields: SceneFields, revision: UInt64) { storage.withLock { ($0.fields, $0.revision) } }
    var topologyRevision: UInt64 { storage.withLock { $0.topologyRevision } }
    subscript(key: String) -> ShaderValue? {
        get { storage.withLock { $0.fields[key] } }
        set {
            storage.withLock {
                guard $0.fields[key] != newValue else { return }
                $0.fields[key] = newValue; $0.revision &+= 1
                if !Self.transformAndAppearanceKeys.contains(key) {
                    $0.assetRevision &+= 1
                }
                if key == "parent" || key == "composition" || key == "children" { $0.topologyRevision &+= 1 }
            }
        }
    }
    func get<T: SceneValueDecodable>(_ key: String, _ fallback: T) -> T {
        storage.withLock { $0.fields.get(key, fallback) }
    }
}

final class SceneEffect: ScriptEffectProxy {
    private struct PassConstantsCache {
        var revision: UInt64?
        var values: SceneFields = [:]
    }

    let bag: SceneBag
    private let passConstantsCache = Mutex(PassConstantsCache())
    init(_ fields: SceneFields) { bag = SceneBag(fields) }
    var name: String {
        let file = bag.get("file", "") as NSString
        let stem =
            file.pathExtension.isEmpty ? file.lastPathComponent : (file.deletingLastPathComponent as NSString).lastPathComponent
        return bag.get("name", stem)
    }
    var visible: Bool {
        get { bag.get("visible", true) }
        set { bag["visible"] = .bool(newValue) }
    }
    var alpha: Double {
        get { bag.get("alpha", 1.0) }
        set { bag["alpha"] = .number(newValue) }
    }
    func getProperty(_ key: String) -> ScriptValue {
        if let direct = bag[key] {
            return direct.scriptVectorOrValue
        }
        let snapshot = bag.snapshot()
        let cached = passConstantsCache.withLock { cache -> ShaderValue? in
            if cache.revision != snapshot.revision {
                var indexed = SceneFields()
                for pass in snapshot.fields.entries("passes") {
                    guard let constants = pass["constantshadervalues"]?.fields else { continue }
                    for (constantKey, value) in constants where indexed[constantKey] == nil {
                        indexed[constantKey] = value
                    }
                }
                cache.values = indexed
                cache.revision = snapshot.revision
            }
            return cache.values[key]
        }
        return cached?.scriptVectorOrValue ?? .null
    }
    func setProperty(_ key: String, value: ScriptValue) { bag[key] = ShaderValue(value) }
}

final class SceneAnimation: ScriptAnimationProxy {
    let bag: SceneBag
    init(_ fields: SceneFields) { bag = SceneBag(fields) }
    var name: String { bag.get("name", "") }
    var frame: Double {
        get { bag.get("frame", 0.0) }
        set { bag["frame"] = .number(newValue) }
    }
    var frameCount: Int { bag.get("framecount", 0) }
    var rate: Double {
        get { bag.get("rate", 1.0) }
        set { bag["rate"] = .number(newValue) }
    }
    var blend: Double {
        get { bag.get("blend", 1.0) }
        set { bag["blend"] = .number(newValue) }
    }
    var isPlaying: Bool { bag.get("playing", bag.get("visible", true)) }
    func play() { bag["playing"] = .bool(true); bag["visible"] = .bool(true) }
    func pause() { bag["playing"] = .bool(false) }
    func stop() { pause(); frame = 0 }
}

final class SceneVideoTextureProxy: ScriptVideoTextureProxy, @unchecked Sendable {
    let controller: VideoWallpaperController

    init(controller: VideoWallpaperController) {
        self.controller = controller
    }

    var duration: Double { controller.duration }
    var rate: Double {
        get { Double(controller.playbackRate) }
        set { controller.playbackRate = Float(newValue) }
    }
    var volume: Double {
        get { Double(controller.volume) }
        set { controller.volume = Float(newValue) }
    }
    func getCurrentTime() -> Double { controller.currentTime }
    func setCurrentTime(_ seconds: Double) { controller.seek(to: seconds) }
    func isPlaying() -> Bool { controller.isPlaying }
    func play() { try? controller.play() }
    func pause() { controller.pause() }
    func stop() { controller.stop() }
}

final class SceneLayer: ScriptLayerProxy {
    struct CachedProps {
        var revision: UInt64 = UInt64.max
        var origin = SIMD3<Double>.zero
        var scale = SIMD3<Double>.one
        var angles = SIMD3<Double>.zero
        var color = SIMD3<Double>.one
        var size = SIMD2<Double>.zero
        var hasExplicitSize = false
        var parallaxDepth = SIMD2<Double>.zero
        var visible = true
        var alpha = 1.0
        var alignmentFactor = SIMD2<Float>.zero
        var hasAttachment = false
        var attachmentName: String?
        var explicitBlend = ""
        var isPlaying = true
    }

    let id: Int
    let kind: SceneObjectKind
    let bag: SceneBag
    let effects: [SceneEffect]
    private let cachedProps = Mutex(CachedProps())
    private let tracks: Mutex<[SceneAnimation]>
    private let scriptAnimations = Mutex<[any ScriptAnimationProxy]>([])
    var animations: [SceneAnimation] { tracks.withLock { $0 } }
    func registerScriptAnimation(_ animation: any ScriptAnimationProxy) {
        scriptAnimations.withLock { animations in
            let id = ObjectIdentifier(animation)
            if !animations.contains(where: { ObjectIdentifier($0) == id }) {
                animations.append(animation)
            }
        }
    }
    func installTracks(_ fields: [SceneFields]) {
        tracks.withLock { if $0.isEmpty { $0 = fields.map(SceneAnimation.init) } }
    }
    let textureAnimation = SceneAnimation([:])
    let videoTexture = Mutex<SceneVideoTextureProxy?>(nil)
    let parent = Mutex<SceneLayer?>(nil)
    let childrenProvider = Mutex<(() -> [SceneLayer])?>(nil)

    func attachVideo(_ controller: VideoWallpaperController) {
        videoTexture.withLock { current in
            if current?.controller === controller { return }
            current = SceneVideoTextureProxy(controller: controller)
        }
    }
    init(_ object: SceneObject) {
        id = object.id; kind = object.kind
        var fields = object.fields.filter { !["effects", "animationlayers"].contains($0.key) }
        if object.kind == .composition {
            if let values = fields["children"]?.list { fields["children"] = .array(values.filter { $0.fields.isEmpty }) }
            if case .object(var definition) = fields["composition"], definition.removeValue(forKey: "objects") != nil {
                fields["composition"] = .object(definition)
            }
        }
        bag = SceneBag(fields)
        effects = object.effects.map(SceneEffect.init)
        tracks = Mutex(object.animationLayers.map(SceneAnimation.init))
    }

    @inline(__always)
    func currentProps() -> CachedProps {
        let rev = bag.revision
        return cachedProps.withLock { cache in
            if cache.revision == rev { return cache }
            let f = bag.fields
            cache.revision = rev
            cache.origin = .init(f.get("origin", SIMD3<Float>.zero))
            var s = SIMD3<Double>(f.get("scale", SIMD3<Float>.one))
            if let rawScale = f["scale"], rawScale.numbers.count == 2 { s.z = 1 }
            cache.scale = s
            cache.angles = .init(f.get("angles", SIMD3<Float>.zero))
            cache.color = .init(f.get("color", SIMD3<Float>.one))
            if let explicitSize = f["size"].flatMap(SIMD2<Float>.decodeSceneValue) {
                cache.size = .init(explicitSize)
                cache.hasExplicitSize = true
            } else {
                cache.size = .zero
                cache.hasExplicitSize = false
            }
            cache.parallaxDepth = .init(f.get("parallaxDepth", f.get("parallaxdepth", SIMD2<Float>.zero)))
            cache.visible = f.get("visible", true)
            cache.alpha = f.get("alpha", 1.0)
            let align = f.get("alignment", "center").lowercased()
            var af = SIMD2<Float>.zero
            if align.contains("left") { af.x = 0.5 }
            if align.contains("right") { af.x = -0.5 }
            if align.contains("top") { af.y = -0.5 }
            if align.contains("bottom") { af.y = 0.5 }
            cache.alignmentFactor = af
            if let att = f["attachment"]?.text, !att.isEmpty {
                cache.hasAttachment = true
                cache.attachmentName = att
            } else {
                cache.hasAttachment = false
                cache.attachmentName = nil
            }
            cache.explicitBlend = SceneRenderer.resolveColorBlendMode(
                f["colorBlendMode"] ?? f["colorblendmode"],
                fallback: f.get("blending", "")
            ).lowercased()
            cache.isPlaying = f.get("playing", true)
            return cache
        }
    }

    var name: String { bag.get("name", "\(kind.rawValue) \(id)") }
    var origin: SIMD3<Double> {
        get { currentProps().origin }
        set {
            guard currentProps().origin != newValue else { return }
            bag["origin"] = ShaderValue(.init(newValue))
        }
    }
    var scale: SIMD3<Double> {
        get { currentProps().scale }
        set {
            guard currentProps().scale != newValue else { return }
            bag["scale"] = ShaderValue(.init(newValue))
        }
    }
    var angles: SIMD3<Double> {
        get { currentProps().angles }
        set {
            guard currentProps().angles != newValue else { return }
            bag["angles"] = ShaderValue(.init(newValue))
        }
    }
    var color: SIMD3<Double> {
        get { currentProps().color }
        set {
            guard currentProps().color != newValue else { return }
            bag["color"] = ShaderValue(.init(newValue))
        }
    }
    var size: SIMD2<Double> {
        get { currentProps().size }
        set {
            guard !currentProps().hasExplicitSize || currentProps().size != newValue else { return }
            bag["size"] = ShaderValue(.init(newValue))
        }
    }
    var parallaxDepth: SIMD2<Double> {
        get { currentProps().parallaxDepth }
        set {
            guard currentProps().parallaxDepth != newValue else { return }
            bag["parallaxDepth"] = ShaderValue(.init(newValue))
        }
    }
    var visible: Bool {
        get { currentProps().visible }
        set {
            let old = currentProps().visible
            guard old != newValue else { return }
            bag["visible"] = .bool(newValue)
            if let vid = videoTexture.withLock({ $0 }) {
                if newValue {
                    vid.play()
                } else {
                    vid.pause()
                }
            }
        }
    }
    var alpha: Double {
        get { currentProps().alpha }
        set {
            guard currentProps().alpha != newValue else { return }
            bag["alpha"] = .number(newValue)
        }
    }
    var volume: Double {
        get { bag.get("volume", 1.0) }
        set { bag["volume"] = .number(newValue) }
    }
    var text: String? {
        get { bag["text"]?.text }
        set { bag["text"] = newValue.map(ShaderValue.string) }
    }
    var isPlaying: Bool { currentProps().isPlaying }
    func play() { bag["playing"] = .bool(true); textureAnimation.play() }
    func pause() { bag["playing"] = .bool(false); textureAnimation.pause() }
    func stop() { pause(); textureAnimation.stop() }
    func getParent() -> (any ScriptLayerProxy)? { parent.withLock { $0 } }
    func setParent(_ newParent: (any ScriptLayerProxy)?) {
        if let sceneParent = newParent as? SceneLayer {
            guard sceneParent !== self else { return }
            parent.withLock { $0 = sceneParent }
            bag["parent"] = .number(Double(sceneParent.id))
        } else {
            parent.withLock { $0 = nil }
            bag["parent"] = .null
        }
    }
    func getChildren() -> [any ScriptLayerProxy] {
        childrenProvider.withLock { $0?() ?? [] }
    }
    func getEffect(named name: String) -> (any ScriptEffectProxy)? { effects.first { $0.name == name } }
    func getEffect(at index: Int) -> (any ScriptEffectProxy)? { effects.indices.contains(index) ? effects[index] : nil }
    var effectCount: Int { effects.count }
    func getAnimation(named name: String) -> (any ScriptAnimationProxy)? {
        if let track = animations.first(where: { $0.name == name }) {
            return track
        }
        return scriptAnimations.withLock { $0.first { $0.name == name } }
    }
    func getAnimation(at index: Int) -> (any ScriptAnimationProxy)? {
        guard index >= 0 else { return nil }
        let puppetAnimations = animations
        if index < puppetAnimations.count {
            return puppetAnimations[index]
        }
        return scriptAnimations.withLock { animations in
            let scriptIndex = index - puppetAnimations.count
            return animations.indices.contains(scriptIndex) ? animations[scriptIndex] : nil
        }
    }
    var animationCount: Int {
        animations.count + scriptAnimations.withLock { $0.count }
    }
    func getTextureAnimation() -> (any ScriptAnimationProxy)? { textureAnimation }
    func getVideoTexture() -> (any ScriptVideoTextureProxy)? { videoTexture.withLock { $0 } }
    func getProperty(_ key: String) -> ScriptValue { bag[key]?.scriptValue ?? .null }
    func setProperty(_ key: String, value: ScriptValue) { bag[key] = ShaderValue(value) }
}

/// Only the renderer owns the host/VM. All VM calls (including synchronous callbacks)
/// run on its frame executor; no proxy or ScriptInstance escapes to an application.
final class SceneScriptBridge: SceneScriptHost, @unchecked Sendable {
    private final class PropertyKeyframeAnimation: @unchecked Sendable {
        enum PlaybackMode: String { case single, loop, mirror }
        enum Tangent {
            case vector(x: Double, y: Double)
            case slope(Double)
        }
        struct Keyframe {
            let frame: Double
            let value: Double
            let front: Tangent?
            let back: Tangent?
        }

        let channels: [[Keyframe]]
        let fps: Double
        let length: Double
        let mode: PlaybackMode
        let isBool: Bool
        let isRelative: Bool
        let name: String
        weak var layer: SceneLayer?
        let write: (ShaderValue) -> Void

        private let lock = NSLock()
        private var playing: Bool
        private var playbackTime: Double
        private var playbackRate: Double
        private var playbackBlend: Double
        private var baseNumberStorage: [Double]

        init(
            channels: [[Keyframe]], fps: Double, length: Double, mode: PlaybackMode,
            isBool: Bool, isRelative: Bool, name: String, isPlaying: Bool, time: Double,
            rate: Double, blend: Double, baseNumbers: [Double], layer: SceneLayer?,
            write: @escaping (ShaderValue) -> Void
        ) {
            self.channels = channels
            self.fps = fps
            self.length = length
            self.mode = mode
            self.isBool = isBool
            self.isRelative = isRelative
            self.name = name
            self.playing = isPlaying
            self.playbackTime = time
            self.playbackRate = rate.isFinite ? rate : 1
            self.playbackBlend = blend.isFinite ? blend : 1
            self.baseNumberStorage = baseNumbers
            self.layer = layer
            self.write = write
        }

        private func withLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var isPlaying: Bool { withLock { playing } }
        var rate: Double {
            get { withLock { playbackRate } }
            set { withLock { if newValue.isFinite { playbackRate = newValue } } }
        }
        var blend: Double {
            get { withLock { playbackBlend } }
            set { withLock { if newValue.isFinite { playbackBlend = newValue } } }
        }
        var frameCount: Int { max(0, Int(length.rounded())) }
        var frame: Double {
            get { withLock { frame(at: playbackTime) } }
            set {
                let value: ShaderValue? = withLock {
                    playbackTime = max(0, newValue) / fps
                    guard playing else { return nil }
                    return evaluatedValueLocked()
                }
                if let value { write(value) }
            }
        }
        var baseNumbers: [Double] {
            get { withLock { baseNumberStorage } }
            set { withLock { baseNumberStorage = newValue } }
        }

        static func parse(
            envelope: SceneFields, baseValue: ShaderValue, layer: SceneLayer?,
            write: @escaping (ShaderValue) -> Void
        ) -> PropertyKeyframeAnimation? {
            guard case .object(let animMap) = envelope["animation"] else { return nil }
            let channelKeys = ["c0", "c1", "c2", "c3"]
            var parsedChannels: [[Keyframe]] = []
            parsedChannels.reserveCapacity(channelKeys.count)
            for key in channelKeys {
                let rawKeys = animMap[key]?.list ?? []
                var keyframes: [Keyframe] = []
                keyframes.reserveCapacity(rawKeys.count)
                for entry in rawKeys {
                    guard case .object(let fields) = entry,
                          let frame = fields["frame"]?.numbers.first,
                          let value = fields["value"]?.numbers.first
                    else { continue }
                    keyframes.append(
                        Keyframe(
                            frame: frame,
                            value: value,
                            front: parseTangent(fields["front"]),
                            back: parseTangent(fields["back"])))
                }
                keyframes.sort { $0.frame < $1.frame }
                parsedChannels.append(keyframes)
            }
            guard parsedChannels.contains(where: { !$0.isEmpty }) else { return nil }

            let options = animMap["options"]?.fields ?? [:]
            let rawFPS = options.get("fps", 60.0)
            let fps = (rawFPS.isFinite && rawFPS > 0) ? rawFPS : 60.0
            let maxFrame = parsedChannels.lazy.flatMap { $0 }.map(\.frame).max() ?? 0
            let rawLength = options.get("length", maxFrame)
            let length = (rawLength.isFinite && rawLength > 0) ? rawLength : max(0, maxFrame)
            let mode = PlaybackMode(rawValue: options.get("mode", "loop").lowercased()) ?? .loop
            let isBool: Bool
            if let valueField = envelope["value"], case .bool = valueField {
                isBool = true
            } else {
                isBool = false
            }

            let isRelative = animMap.get("relative", false)
            let animationName = options.get("name", "")
            let startPaused = options.get("startpaused", !animationName.isEmpty)
            let isPlaying = options.get("autostart", !startPaused)
            return PropertyKeyframeAnimation(
                channels: parsedChannels,
                fps: fps,
                length: length,
                mode: mode,
                isBool: isBool,
                isRelative: isRelative,
                name: animationName,
                isPlaying: isPlaying,
                time: 0,
                rate: options.get("rate", 1.0),
                blend: options.get("blend", 1.0),
                baseNumbers: baseValue.numbers,
                layer: layer,
                write: write)
        }

        private static func parseTangent(_ value: ShaderValue?) -> Tangent? {
            guard let value else { return nil }
            if case .object(let dict) = value {
                let x = dict["x"]?.numbers.first ?? 0
                let y = dict["y"]?.numbers.first ?? 0
                return x.isFinite && y.isFinite ? .vector(x: x, y: y) : nil
            }
            let nums = value.numbers
            if nums.count >= 2 { return .vector(x: nums[0], y: nums[1]) }
            if nums.count == 1 { return .slope(nums[0]) }
            return nil
        }

        private func frame(at elapsed: Double) -> Double {
            let rawFrame = max(0, elapsed) * fps
            guard length > 0 else { return 0 }
            switch mode {
            case .single:
                return min(length, rawFrame)
            case .loop:
                var phase = rawFrame.truncatingRemainder(dividingBy: length)
                if phase < 0 { phase += length }
                return phase
            case .mirror:
                let period = length * 2
                var phase = rawFrame.truncatingRemainder(dividingBy: period)
                if phase < 0 { phase += period }
                return phase <= length ? phase : (period - phase)
            }
        }

        private func evaluateChannel(_ keys: [Keyframe], at f: Double) -> Double? {
            guard let first = keys.first else { return nil }
            if keys.count == 1 || f <= first.frame { return first.value }
            if let last = keys.last, f >= last.frame { return last.value }
            for i in 0..<(keys.count - 1) {
                let k0 = keys[i], k1 = keys[i + 1]
                if f <= k1.frame {
                    let df = k1.frame - k0.frame
                    guard df > 1e-12 else { return k1.value }
                    return interpolateSegment(k0: k0, k1: k1, df: df, at: f)
                }
            }
            return keys.last?.value
        }

        private func interpolateSegment(k0: Keyframe, k1: Keyframe, df: Double, at f: Double) -> Double {
            if k0.front == nil && k1.back == nil {
                let t = (f - k0.frame) / df
                return k0.value + (k1.value - k0.value) * t
            }
            let hasSlope: Bool
            if case .slope = k0.front { hasSlope = true }
            else if case .slope = k1.back { hasSlope = true }
            else { hasSlope = false }

            let p0 = (x: k0.frame, y: k0.value)
            let p3 = (x: k1.frame, y: k1.value)
            let p1: (x: Double, y: Double)
            switch k0.front {
            case .vector(let fx, let fy):
                p1 = (k0.frame + min(df, max(0, fx)), k0.value + fy)
            case .slope(let m):
                p1 = (k0.frame + df / 3.0, k0.value + m * (df / 3.0))
            case nil:
                p1 = hasSlope ? (k0.frame + df / 3.0, k0.value) : p0
            }
            let p2: (x: Double, y: Double)
            switch k1.back {
            case .vector(let bx, let by):
                p2 = (k1.frame + max(-df, min(0, bx)), k1.value + by)
            case .slope(let m):
                p2 = (k1.frame - df / 3.0, k1.value - m * (df / 3.0))
            case nil:
                p2 = hasSlope ? (k1.frame - df / 3.0, k1.value) : p3
            }

            @inline(__always)
            func cubic(_ v0: Double, _ v1: Double, _ v2: Double, _ v3: Double, _ u: Double) -> Double {
                let mu = 1 - u
                let mu2 = mu * mu
                let u2 = u * u
                return mu2 * mu * v0 + 3 * mu2 * u * v1 + 3 * mu * u2 * v2 + u2 * u * v3
            }

            var lo = 0.0, hi = 1.0
            for _ in 0..<32 {
                let mid = (lo + hi) * 0.5
                if cubic(p0.x, p1.x, p2.x, p3.x, mid) < f { lo = mid } else { hi = mid }
            }
            let u = (lo + hi) * 0.5
            return cubic(p0.y, p1.y, p2.y, p3.y, u)
        }

        private func evaluatedValueLocked() -> ShaderValue {
            let f = frame(at: playbackTime)
            let highestAnimated = channels.lastIndex { !$0.isEmpty } ?? 0
            let count = max(baseNumberStorage.count, highestAnimated + 1)
            var components = (0..<count).map { idx in
                idx < baseNumberStorage.count ? baseNumberStorage[idx] : 0.0
            }
            for (idx, keys) in channels.enumerated() where idx < count && !keys.isEmpty {
                if let val = evaluateChannel(keys, at: f) {
                    components[idx] = isRelative ? (components[idx] + val) : val
                }
            }
            if count <= 1 {
                let v = components.first ?? 0
                return isBool ? .bool(v >= 0.5) : .number(v)
            }
            return .array(components.map(ShaderValue.number))
        }

        private func baseOutputValueLocked() -> ShaderValue {
            if baseNumberStorage.count <= 1 {
                let v = baseNumberStorage.first ?? 0
                return isBool ? .bool(v >= 0.5) : .number(v)
            }
            return .array(baseNumberStorage.map(ShaderValue.number))
        }

        func apply() {
            let value: ShaderValue? = withLock {
                guard playing else { return nil }
                return evaluatedValueLocked()
            }
            if let value { write(value) }
        }

        func advanceAndApply(_ dt: Double) {
            let value: ShaderValue? = withLock {
                guard playing else { return nil }
                if dt.isFinite, dt > 0 { playbackTime += dt * playbackRate }
                return evaluatedValueLocked()
            }
            if let value { write(value) }
        }

        func play() {
            let value: ShaderValue = withLock {
                playing = true
                return evaluatedValueLocked()
            }
            write(value)
        }

        func pause() {
            withLock { playing = false }
        }

        func stop() {
            let baseValue: ShaderValue = withLock {
                playing = false
                playbackTime = 0
                return baseOutputValueLocked()
            }
            write(baseValue)
        }
    }

    private final class PropertyKeyframeAnimationProxy: ScriptAnimationProxy, @unchecked Sendable {
        let name: String
        private let lock = NSLock()
        private var animations: [PropertyKeyframeAnimation]

        init(name: String, animation: PropertyKeyframeAnimation) {
            self.name = name
            self.animations = [animation]
        }

        func add(_ animation: PropertyKeyframeAnimation) {
            lock.lock()
            if !animations.contains(where: { $0 === animation }) {
                animations.append(animation)
            }
            lock.unlock()
        }

        private func snapshot() -> [PropertyKeyframeAnimation] {
            lock.lock()
            defer { lock.unlock() }
            return animations
        }

        var frame: Double {
            get { snapshot().first?.frame ?? 0 }
            set { snapshot().forEach { $0.frame = newValue } }
        }
        var frameCount: Int { snapshot().map(\.frameCount).max() ?? 0 }
        var rate: Double {
            get { snapshot().first?.rate ?? 1 }
            set { snapshot().forEach { $0.rate = newValue } }
        }
        var blend: Double {
            get { snapshot().first?.blend ?? 1 }
            set { snapshot().forEach { $0.blend = newValue } }
        }
        var isPlaying: Bool { snapshot().contains { $0.isPlaying } }
        func play() { snapshot().forEach { $0.play() } }
        func pause() { snapshot().forEach { $0.pause() } }
        func stop() { snapshot().forEach { $0.stop() } }
    }


    private(set) var layers: [SceneLayer]
    private(set) var layerOrderRevision: UInt64 = 0
    private let initialLayerConfigs: [(name: String, fields: SceneFields)]
    private var runtimeVFS: (any VirtualFileSystem)?
    let general: SceneBag
    let camera: SceneBag
    var input = ScriptInputState.zero
    var users: [String: UserPropertyValue]
    private func conditionedScriptValue(_ value: ScriptValue, condition: ShaderValue?) -> ScriptValue {
        guard let condition else { return value }
        func one(_ condition: ShaderValue) -> Bool {
            let expected = condition.envelope?["value"] ?? condition
            switch (value, expected.base) {
            case (.string(let a), .string(let b)): return a == b
            case (.bool(let a), .bool(let b)): return a == b
            case (.number(let a), .number(let b)): return abs(a - b) <= 1e-9
            case (.bool(let a), .number(let b)): return (a ? 1.0 : 0.0) == b
            case (.number(let a), .bool(let b)): return a == (b ? 1.0 : 0.0)
            case (.string(let a), .number(let b)): return Double(a).map { abs($0 - b) <= 1e-9 } ?? false
            case (.number(let a), .string(let b)): return Double(b).map { abs($0 - a) <= 1e-9 } ?? false
            case (.string(let a), .bool(let b)): return (a as NSString).boolValue == b
            case (.bool(let a), .string(let b)): return a == (b as NSString).boolValue
            default: return false
            }
        }
        if case .array(let accepted) = condition.base { return .bool(accepted.contains(where: one)) }
        return .bool(one(condition))
    }
    private(set) var engine: SceneScriptEngine?
    private var updates: [(ScriptInstance, () -> ScriptValue, (ScriptValue) -> Void)] = []
    private var propertyAnimations: [PropertyKeyframeAnimation] = []
    private var propertyAnimationGroups: [ObjectIdentifier: [String: PropertyKeyframeAnimationProxy]] = [:]
    private var setters: [String: [(ScriptValue) -> Void]] = [:]
    private(set) var warnings: [String] = []
    private var seenWarningKeys = Set<String>()

    func recordWarning(key: String, message: String) {
        guard seenWarningKeys.insert(key).inserted else { return }
        warnings.append(message)
    }

    init(_ document: SceneDocument, users: [String: UserPropertyValue]) throws {
        self.users = users
        general = SceneBag(document.general); camera = SceneBag(document.camera)
        initialLayerConfigs = document.objects.map { ($0.name, $0.fields) }
        layers = document.objects.map(SceneLayer.init)
        for l in layers { attachChildrenProvider(to: l) }
        try linkParents()
    }
    func linkParents() throws {
        let byID = Dictionary(uniqueKeysWithValues: layers.map { ($0.id, $0) })
        var parents: [Int: Int] = [:]
        for l in layers where l.kind == .composition {
            let ids = l.bag["children"]?.list ?? l.bag["composition"]?.list ?? []
            for child in ids.compactMap(Int.decodeSceneValue) { parents[child] = l.id }
        }
        for l in layers {
            if let id = l.bag["parent"].flatMap(Int.decodeSceneValue) { parents[l.id] = id }
        }
        for l in layers {
            var path: Set<Int> = [l.id], next = l.id
            while let id = parents[next] {
                guard path.insert(id).inserted else { throw KabeError.invalidFormat("Cyclic scene parent at \(id)") }
                next = id
            }
        }
        for l in layers {
            l.parent.withLock { $0 = parents[l.id].flatMap { byID[$0] } }
        }
    }

    private func registerNamedPropertyAnimation(_ animation: PropertyKeyframeAnimation, layer: SceneLayer?) {
        guard !animation.name.isEmpty, let layer else { return }
        let layerID = ObjectIdentifier(layer)
        var groups = propertyAnimationGroups[layerID] ?? [:]
        if let group = groups[animation.name] {
            group.add(animation)
        } else {
            let group = PropertyKeyframeAnimationProxy(name: animation.name, animation: animation)
            groups[animation.name] = group
            layer.registerScriptAnimation(group)
        }
        propertyAnimationGroups[layerID] = groups
    }

    func bindScene(vfs: any VirtualFileSystem) throws {
        runtimeVFS = vfs
        try bind(general, vfs: vfs); try bind(camera, vfs: vfs)
        for l in layers {
            try bind(l.bag, layer: l, vfs: vfs)
            for e in l.effects { try bind(e.bag, layer: l, effect: e, vfs: vfs) }
            for a in l.animations { try bind(a.bag, layer: l, vfs: vfs) }
        }
        if !users.isEmpty {
            engine?.updateUserProperties(users)
        }
    }
    func bind(_ bag: SceneBag, layer: SceneLayer? = nil, effect: SceneEffect? = nil, vfs: any VirtualFileSystem) throws {
        typealias Read = () -> ShaderValue
        typealias Write = (ShaderValue) -> Void
        func walk(_ raw: ShaderValue, key: String, read: @escaping Read, write: @escaping Write) throws {
            if raw.envelope != nil {
                let bound = try SceneBoundValue<ShaderValue>(raw: raw)
                write(bound.value)
                let set: (ScriptValue) -> Void = { if $0 != .null { write(ShaderValue($0)) } }
                let writeIfChanged: Write = { newValue in
                    guard read() != newValue else { return }
                    write(newValue)
                }
                if let env = raw.envelope,
                   let anim = PropertyKeyframeAnimation.parse(
                       envelope: env, baseValue: bound.value, layer: layer, write: writeIfChanged) {
                    let index = propertyAnimations.count
                    propertyAnimations.append(anim)
                    registerNamedPropertyAnimation(anim, layer: layer)
                    if let u = bound.user {
                        let condition = bound.userCondition
                        let animSetter: (ScriptValue) -> Void = { [weak self] rawValue in
                            guard rawValue != .null, let self, self.propertyAnimations.indices.contains(index) else { return }
                            let val = self.conditionedScriptValue(rawValue, condition: condition)
                            self.propertyAnimations[index].baseNumbers = ShaderValue(val).numbers
                            self.propertyAnimations[index].apply()
                        }
                        setters[u, default: []].append(animSetter)
                        if let initial = users[u] { animSetter(ScriptValue(initial)) }
                    }
                    propertyAnimations[index].apply()
                } else if let u = bound.user {
                    let condition = bound.userCondition
                    let userSet: (ScriptValue) -> Void = { [weak self] rawValue in
                        guard let self else { return }
                        set(self.conditionedScriptValue(rawValue, condition: condition))
                    }
                    setters[u, default: []].append(userSet)
                    if let initial = users[u] { userSet(ScriptValue(initial)) }
                }
                if let source = bound.script, !source.isEmpty {
                    let vm = engine ?? SceneScriptEngine(host: self)
                    engine = vm
                    let script = source.hasSuffix(".js") && vfs.exists(source) ? try vfs.readString(source) : source
                    let scriptPropOverrides = bound.scriptProperties.mapValues { rawProp -> ScriptValue in
                        if rawProp.envelope != nil, let boundProp = try? SceneBoundValue<ShaderValue>(raw: rawProp) {
                            if let userKey = boundProp.user, let initialUser = users[userKey] {
                                return self.conditionedScriptValue(ScriptValue(initialUser), condition: boundProp.userCondition)
                            }
                            return boundProp.value.scriptVectorOrValue
                        }
                        return rawProp.scriptVectorOrValue
                    }
                    let instance = vm.loadScript(
                        script, layer: layer, effect: effect,
                        scriptPropertyOverrides: scriptPropOverrides)
                    guard instance.isValid else {
                        let owner = layer?.name ?? "scene"
                        recordWarning(
                            key: "script:\(owner):\(key):\(instance.lastError ?? "")",
                            message: "Script on '\(owner).\(key)' disabled: \(instance.lastError ?? "compile/load error")")
                        return
                    }
                    for (propName, rawProp) in bound.scriptProperties {
                        guard rawProp.envelope != nil,
                              let boundProp = try? SceneBoundValue<ShaderValue>(raw: rawProp),
                              let userKey = boundProp.user else { continue }
                        let condition = boundProp.userCondition
                        let propSetter: (ScriptValue) -> Void = { [weak self, weak instance] rawValue in
                            guard let self, let instance, rawValue != .null else { return }
                            let conditioned = self.conditionedScriptValue(rawValue, condition: condition)
                            instance.setScriptProperty(propName, value: conditioned)
                        }
                        setters[userKey, default: []].append(propSetter)
                    }
                    let get: () -> ScriptValue = {
                        let v = read()
                        return ["text", "font", "name"].contains(key) ? v.scriptValue : v.scriptVectorOrValue
                    }
                    if instance.hasInit, let result = instance.evaluateInitIfReturned(get()) { set(result) }
                    if instance.hasUpdate { updates.append((instance, get, set)) }
                }
            } else if case .array(let values) = raw {
                for (i, value) in values.enumerated() {
                    try walk(
                        value, key: key,
                        read: {
                            let a = read().list
                            return a.indices.contains(i) ? a[i] : .null
                        },
                        write: {
                            var a = read().list
                            if a.indices.contains(i) { a[i] = $0; write(.array(a)) }
                        })
                }
            } else if case .object(let values) = raw {
                for k in values.keys.sorted() {
                    try walk(
                        values[k]!, key: k, read: { read().fields[k] ?? .null },
                        write: {
                            var o = read().fields; o[k] = $0; write(.object(o))
                        })
                }
            }
        }
        for (key, value) in bag.fields.sorted(by: { $0.key < $1.key }) {
            try walk(value, key: key, read: { bag[key] ?? .null }, write: { bag[key] = $0 })
        }
    }
    func tick(_ dt: Double) {
        for animation in propertyAnimations {
            guard animation.isPlaying else { continue }
            guard animation.layer?.isPlaying ?? true else { continue }
            animation.advanceAndApply(dt)
        }
        engine?.tick(deltaTime: dt)
        for (instance, get, set) in updates {
            if let result = instance.evaluateUpdateIfReturned(get()) {
                set(result)
            }
        }
    }
    private static func rawScriptValue(_ value: ShaderValue) -> ScriptValue {
        switch value {
        case .string(let s): return .string(s)
        case .number(let n): return .number(n)
        case .bool(let b): return .bool(b)
        case .array(let a): return .array(a.map(rawScriptValue))
        case .object(let o): return .object(o.mapValues(rawScriptValue))
        case .null: return .null
        }
    }

    func initialLayerConfig(named name: String) -> ScriptValue {
        guard let entry = initialLayerConfigs.first(where: { $0.name == name }) else { return .null }
        return Self.rawScriptValue(.object(entry.fields))
    }

    func initialLayerConfig(at index: Int) -> ScriptValue {
        guard initialLayerConfigs.indices.contains(index) else { return .null }
        return Self.rawScriptValue(.object(initialLayerConfigs[index].fields))
    }

    func resolveAssetPath(_ path: String, workshopID: String?) -> String {
        runtimeVFS?.resolveWorkshopAsset(path, workshopID: workshopID) ?? path
    }

    func createLayer(path: String) -> (any ScriptLayerProxy)? {
        let resolvedPath = resolveAssetPath(path, workshopID: nil)
        let id = (layers.map(\.id).max() ?? 0) + 1
        let fields: SceneFields = [
            "id": .number(Double(id)),
            "image": .string(resolvedPath),
            "origin": .string("0 0 0"),
            "scale": .string("1 1 1"),
            "angles": .string("0 0 0"),
            "visible": .bool(true),
            "alpha": .number(1),
            "name": .string((resolvedPath as NSString).lastPathComponent)
        ]
        let layer = SceneLayer(SceneObject(id: id, kind: .image, fields: fields))
        attachChildrenProvider(to: layer)
        layers.append(layer)
        layerOrderRevision &+= 1
        if let vfs = runtimeVFS {
            try? bind(layer.bag, layer: layer, vfs: vfs)
            try? linkParents()
        }
        return layer
    }

    func createLayer(config: [String: ScriptValue]) -> (any ScriptLayerProxy)? {
        var fields: SceneFields = config.mapValues(ShaderValue.init)
        let id = (layers.map(\.id).max() ?? 0) + 1
        fields["id"] = .number(Double(id))
        let kind = SceneDocument.resolveKind(for: fields)
        let layer = SceneLayer(SceneObject(id: id, kind: kind, fields: fields))
        attachChildrenProvider(to: layer)
        layers.append(layer)
        layerOrderRevision &+= 1
        if let vfs = runtimeVFS {
            try? bind(layer.bag, layer: layer, vfs: vfs)
            for e in layer.effects { try? bind(e.bag, layer: layer, effect: e, vfs: vfs) }
            for a in layer.animations { try? bind(a.bag, layer: layer, vfs: vfs) }
            try? linkParents()
        }
        return layer
    }

    private func attachChildrenProvider(to layer: SceneLayer) {
        layer.childrenProvider.withLock {
            $0 = { [weak self, weak layer] in
                guard let self, let layer else { return [] }
                return self.layers.filter { $0.parent.withLock { $0 } === layer }
            }
        }
    }

    func sortLayer(_ proxy: any ScriptLayerProxy, index: Int) {
        guard let layer = proxy as? SceneLayer, let old = layers.firstIndex(where: { $0 === layer }) else { return }
        layers.remove(at: old)
        layers.insert(layer, at: min(max(0, index), layers.count))
        layerOrderRevision &+= 1
    }

    func destroyLayer(_ proxy: any ScriptLayerProxy) {
        guard let layer = proxy as? SceneLayer else { return }
        layer.visible = false
        layer.videoTexture.withLock { current in
            current?.pause()
            current = nil
        }
        layers.removeAll { $0 === layer }
        layerOrderRevision &+= 1
    }

    func teardown() {
        updates.removeAll()
        propertyAnimations.removeAll()
        propertyAnimationGroups.removeAll()
        setters.removeAll()
        engine = nil
    }
    func updateUsers(_ changes: [String: UserPropertyValue]) {
        users.merge(changes) { _, new in new }
        for (key, value) in changes { setters[key]?.forEach { $0(ScriptValue(value)) } }
        engine?.updateUserProperties(changes)
    }
    func inputState() -> ScriptInputState { input }
    var layerCount: Int { layers.count }
    func layer(named name: String) -> (any ScriptLayerProxy)? { layers.first { $0.name == name } }
    func layer(at index: Int) -> (any ScriptLayerProxy)? { layers.indices.contains(index) ? layers[index] : nil }
    func allLayerNames() -> [String] { layers.map(\.name) }
    func userPropertiesSnapshot() -> [String: UserPropertyValue] { users }
}
