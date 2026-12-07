import Foundation
import KabeCore
import KabeScript
import KabeShader
import Synchronization

final class SceneBag: Sendable {
    private struct State { var fields: SceneFields; var revision: UInt64 = 0; var topologyRevision: UInt64 = 0 }
    private let storage: Mutex<State>
    init(_ fields: SceneFields) { storage = Mutex(State(fields: fields)) }
    var fields: SceneFields { storage.withLock { $0.fields } }
    var revision: UInt64 { storage.withLock { $0.revision } }
    var topologyRevision: UInt64 { storage.withLock { $0.topologyRevision } }
    subscript(key: String) -> ShaderValue? {
        get { storage.withLock { $0.fields[key] } }
        set {
            storage.withLock {
                guard $0.fields[key] != newValue else { return }
                $0.fields[key] = newValue; $0.revision &+= 1
                if key == "parent" || key == "composition" || key == "children" { $0.topologyRevision &+= 1 }
            }
        }
    }
    func get<T: SceneValueDecodable>(_ key: String, _ fallback: T) -> T {
        storage.withLock { $0.fields.get(key, fallback) }
    }
}

final class SceneEffect: ScriptEffectProxy {
    let bag: SceneBag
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
        let value = bag[key] ?? bag.fields.entries("passes").lazy.compactMap { $0["constantshadervalues"]?.fields[key] }.first
        return value?.scriptVectorOrValue ?? .null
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

final class SceneLayer: ScriptLayerProxy {
    let id: Int
    let kind: SceneObjectKind
    let bag: SceneBag
    let effects: [SceneEffect]
    private let tracks: Mutex<[SceneAnimation]>
    var animations: [SceneAnimation] { tracks.withLock { $0 } }
    func installTracks(_ fields: [SceneFields]) {
        tracks.withLock { if $0.isEmpty { $0 = fields.map(SceneAnimation.init) } }
    }
    let textureAnimation = SceneAnimation([:])
    let parent = Mutex<SceneLayer?>(nil)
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
    var name: String { bag.get("name", "\(kind.rawValue) \(id)") }
    private func vec(_ key: String, _ fallback: SIMD3<Float>) -> SIMD3<Double> { .init(bag.get(key, fallback)) }
    var origin: SIMD3<Double> {
        get { vec("origin", .zero) }
        set { bag["origin"] = ShaderValue(.init(newValue)) }
    }
    var scale: SIMD3<Double> {
        get {
            var s = vec("scale", .one)
            if bag["scale"]?.numbers.count == 2 { s.z = 1 }
            return s
        }
        set { bag["scale"] = ShaderValue(.init(newValue)) }
    }
    var angles: SIMD3<Double> {
        get { vec("angles", .zero) }
        set { bag["angles"] = ShaderValue(.init(newValue)) }
    }
    var color: SIMD3<Double> {
        get { vec("color", .one) }
        set { bag["color"] = ShaderValue(.init(newValue)) }
    }
    var size: SIMD2<Double> {
        get { .init(bag.get("size", SIMD2<Float>.zero)) }
        set { bag["size"] = ShaderValue(.init(newValue)) }
    }
    var parallaxDepth: SIMD2<Double> {
        get { .init(bag.get("parallaxDepth", bag.get("parallaxdepth", SIMD2<Float>.zero))) }
        set { bag["parallaxDepth"] = ShaderValue(.init(newValue)) }
    }
    var visible: Bool {
        get { bag.get("visible", true) }
        set { bag["visible"] = .bool(newValue) }
    }
    var alpha: Double {
        get { bag.get("alpha", 1.0) }
        set { bag["alpha"] = .number(newValue) }
    }
    var volume: Double {
        get { bag.get("volume", 1.0) }
        set { bag["volume"] = .number(newValue) }
    }
    var text: String? {
        get { bag["text"]?.text }
        set { bag["text"] = newValue.map(ShaderValue.string) }
    }
    var isPlaying: Bool { bag.get("playing", true) }
    func play() { bag["playing"] = .bool(true); textureAnimation.play() }
    func pause() { bag["playing"] = .bool(false); textureAnimation.pause() }
    func stop() { pause(); textureAnimation.stop() }
    func getParent() -> (any ScriptLayerProxy)? { parent.withLock { $0 } }
    func getEffect(named name: String) -> (any ScriptEffectProxy)? { effects.first { $0.name == name } }
    func getEffect(at index: Int) -> (any ScriptEffectProxy)? { effects.indices.contains(index) ? effects[index] : nil }
    var effectCount: Int { effects.count }
    func getAnimation(named name: String) -> (any ScriptAnimationProxy)? { animations.first { $0.name == name } }
    func getAnimation(at index: Int) -> (any ScriptAnimationProxy)? {
        animations.indices.contains(index) ? animations[index] : nil
    }
    var animationCount: Int { animations.count }
    func getTextureAnimation() -> (any ScriptAnimationProxy)? { textureAnimation }
    func getProperty(_ key: String) -> ScriptValue { bag[key]?.scriptValue ?? .null }
    func setProperty(_ key: String, value: ScriptValue) { bag[key] = ShaderValue(value) }
}

/// Only the renderer owns the host/VM. All VM calls (including synchronous callbacks)
/// run on its frame executor; no proxy or ScriptInstance escapes to an application.
final class SceneScriptBridge: SceneScriptHost, @unchecked Sendable {
    let layers: [SceneLayer]
    let general: SceneBag
    let camera: SceneBag
    var input = ScriptInputState.zero
    var users: [String: UserPropertyValue]
    private(set) var engine: SceneScriptEngine?
    private var updates: [(ScriptInstance, () -> ScriptValue, (ScriptValue) -> Void)] = []
    private var setters: [String: [(ScriptValue) -> Void]] = [:]

    init(_ document: SceneDocument, users: [String: UserPropertyValue]) throws {
        self.users = users
        general = SceneBag(document.general); camera = SceneBag(document.camera)
        layers = document.objects.map(SceneLayer.init)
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

    func bindScene(vfs: any VirtualFileSystem) throws {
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
                if let u = bound.user {
                    setters[u, default: []].append(set)
                    if let initial = users[u] { set(ScriptValue(initial)) }
                }
                if let source = bound.script, !source.isEmpty {
                    let vm = engine ?? SceneScriptEngine(host: self)
                    engine = vm
                    let script = source.hasSuffix(".js") && vfs.exists(source) ? try vfs.readString(source) : source
                    let instance = vm.loadScript(
                        script, layer: layer, effect: effect,
                        scriptPropertyOverrides: bound.scriptProperties.mapValues(\.scriptVectorOrValue))
                    guard instance.isValid else { throw KabeError.scriptExecutionFailed(instance.lastError ?? key) }
                    let get: () -> ScriptValue = {
                        let v = read()
                        return ["text", "font", "name"].contains(key) ? v.scriptValue : v.scriptVectorOrValue
                    }
                    if instance.hasInit { set(instance.evaluateInit(get())) }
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
        engine?.tick(deltaTime: dt)
        for (instance, get, set) in updates { set(instance.evaluateUpdate(get())) }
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
