import XCTest
import simd
import KabeCore
@testable import KabeScript

// MARK: - Test Doubles

private final class MockAnimationProxy: ScriptAnimationProxy, @unchecked Sendable {
    private let lock = NSLock()
    let name: String
    private var _frame: Double = 0
    let frameCount: Int
    private var _rate: Double = 1.0
    private var _blend: Double = 1.0
    private var _isPlaying: Bool = false

    init(name: String, frameCount: Int = 60) {
        self.name = name
        self.frameCount = frameCount
    }

    var frame: Double {
        get { lock.withLock { _frame } }
        set { lock.withLock { _frame = newValue } }
    }
    var rate: Double {
        get { lock.withLock { _rate } }
        set { lock.withLock { _rate = newValue } }
    }
    var blend: Double {
        get { lock.withLock { _blend } }
        set { lock.withLock { _blend = newValue } }
    }
    var isPlaying: Bool {
        lock.withLock { _isPlaying }
    }

    func play() { lock.withLock { _isPlaying = true } }
    func pause() { lock.withLock { _isPlaying = false } }
    func stop() { lock.withLock { _isPlaying = false; _frame = 0 } }
}

private final class MockEffectProxy: ScriptEffectProxy, @unchecked Sendable {
    private let lock = NSLock()
    let name: String
    private var _visible: Bool = true
    private var _alpha: Double = 1.0
    private var properties: [String: ScriptValue] = [:]

    init(name: String, properties: [String: ScriptValue] = [:]) {
        self.name = name
        self.properties = properties
    }

    var visible: Bool {
        get { lock.withLock { _visible } }
        set { lock.withLock { _visible = newValue } }
    }
    var alpha: Double {
        get { lock.withLock { _alpha } }
        set { lock.withLock { _alpha = newValue } }
    }

    func getProperty(_ key: String) -> ScriptValue {
        lock.withLock { properties[key] ?? .null }
    }

    func setProperty(_ key: String, value: ScriptValue) {
        lock.withLock { properties[key] = value }
    }
}

private final class MockVideoTextureProxy: ScriptVideoTextureProxy, @unchecked Sendable {
    private let lock = NSLock()
    let duration: Double
    private var _rate: Double = 1.0
    private var _volume: Double = 1.0
    private var _currentTime: Double = 0.0
    private var _playing: Bool = false

    init(duration: Double = 12.0) {
        self.duration = duration
    }

    var rate: Double {
        get { lock.withLock { _rate } }
        set { lock.withLock { _rate = newValue } }
    }
    var volume: Double {
        get { lock.withLock { _volume } }
        set { lock.withLock { _volume = newValue } }
    }
    func getCurrentTime() -> Double { lock.withLock { _currentTime } }
    func setCurrentTime(_ seconds: Double) { lock.withLock { _currentTime = seconds } }
    func isPlaying() -> Bool { lock.withLock { _playing } }
    func play() { lock.withLock { _playing = true } }
    func pause() { lock.withLock { _playing = false } }
    func stop() { lock.withLock { _playing = false; _currentTime = 0 } }
}

private final class MockLayerProxy: ScriptLayerProxy, @unchecked Sendable {
    private let lock = NSLock()
    let id: Int
    let name: String
    private var _origin: SIMD3<Double>
    private var _scale: SIMD3<Double>
    private var _angles: SIMD3<Double>
    private var _size: SIMD2<Double>
    private var _visible: Bool
    private var _alpha: Double
    private var _color: SIMD3<Double>
    private var _parallaxDepth: SIMD2<Double>
    private var _text: String?
    private var _volume: Double = 1.0
    private var _isPlaying: Bool = false
    private weak var parentLayer: MockLayerProxy?
    private var effects: [MockEffectProxy]
    private var animations: [MockAnimationProxy]
    private var textureAnimation: MockAnimationProxy?
    private var videoTexture: MockVideoTextureProxy?
    private var properties: [String: ScriptValue] = [:]

    init(
        id: Int,
        name: String,
        origin: SIMD3<Double> = .zero,
        scale: SIMD3<Double> = SIMD3<Double>(1, 1, 1),
        angles: SIMD3<Double> = .zero,
        size: SIMD2<Double> = SIMD2<Double>(100, 100),
        visible: Bool = true,
        alpha: Double = 1.0,
        color: SIMD3<Double> = SIMD3<Double>(1, 1, 1),
        parallaxDepth: SIMD2<Double> = SIMD2<Double>(1, 1),
        text: String? = nil,
        parent: MockLayerProxy? = nil,
        effects: [MockEffectProxy] = [],
        animations: [MockAnimationProxy] = [],
        textureAnimation: MockAnimationProxy? = nil,
        videoTexture: MockVideoTextureProxy? = nil
    ) {
        self.id = id
        self.name = name
        self._origin = origin
        self._scale = scale
        self._angles = angles
        self._size = size
        self._visible = visible
        self._alpha = alpha
        self._color = color
        self._parallaxDepth = parallaxDepth
        self._text = text
        self.parentLayer = parent
        self.effects = effects
        self.animations = animations
        self.textureAnimation = textureAnimation
        self.videoTexture = videoTexture
    }

    var origin: SIMD3<Double> {
        get { lock.withLock { _origin } }
        set { lock.withLock { _origin = newValue } }
    }
    var scale: SIMD3<Double> {
        get { lock.withLock { _scale } }
        set { lock.withLock { _scale = newValue } }
    }
    var angles: SIMD3<Double> {
        get { lock.withLock { _angles } }
        set { lock.withLock { _angles = newValue } }
    }
    var size: SIMD2<Double> {
        get { lock.withLock { _size } }
        set { lock.withLock { _size = newValue } }
    }
    var visible: Bool {
        get { lock.withLock { _visible } }
        set { lock.withLock { _visible = newValue } }
    }
    var alpha: Double {
        get { lock.withLock { _alpha } }
        set { lock.withLock { _alpha = newValue } }
    }
    var color: SIMD3<Double> {
        get { lock.withLock { _color } }
        set { lock.withLock { _color = newValue } }
    }
    var parallaxDepth: SIMD2<Double> {
        get { lock.withLock { _parallaxDepth } }
        set { lock.withLock { _parallaxDepth = newValue } }
    }
    var text: String? {
        get { lock.withLock { _text } }
        set { lock.withLock { _text = newValue } }
    }
    var volume: Double {
        get { lock.withLock { _volume } }
        set { lock.withLock { _volume = newValue } }
    }
    var isPlaying: Bool {
        lock.withLock { _isPlaying }
    }

    func play() { lock.withLock { _isPlaying = true } }
    func pause() { lock.withLock { _isPlaying = false } }
    func stop() { lock.withLock { _isPlaying = false } }

    func getParent() -> (any ScriptLayerProxy)? { parentLayer }

    var effectCount: Int { effects.count }
    func getEffect(named name: String) -> (any ScriptEffectProxy)? {
        effects.first { $0.name == name }
    }
    func getEffect(at index: Int) -> (any ScriptEffectProxy)? {
        effects.indices.contains(index) ? effects[index] : nil
    }

    var animationCount: Int { animations.count }
    func getAnimation(named name: String) -> (any ScriptAnimationProxy)? {
        animations.first { $0.name == name }
    }
    func getAnimation(at index: Int) -> (any ScriptAnimationProxy)? {
        animations.indices.contains(index) ? animations[index] : nil
    }
    func getTextureAnimation() -> (any ScriptAnimationProxy)? {
        textureAnimation
    }
    func getVideoTexture() -> (any ScriptVideoTextureProxy)? {
        videoTexture
    }

    func getProperty(_ key: String) -> ScriptValue {
        lock.withLock { properties[key] ?? .null }
    }
    func setProperty(_ key: String, value: ScriptValue) {
        lock.withLock { properties[key] = value }
    }
}

private final class MockSceneHost: SceneScriptHost, @unchecked Sendable {
    private let lock = NSLock()
    private var _sceneState = ScriptSceneState.default
    private var _inputState = ScriptInputState.zero
    private var _mediaState = ScriptMediaState.empty
    private var _layers: [MockLayerProxy]
    private var _userProperties: [String: UserPropertyValue]
    private var _initialConfigs: [String: ScriptValue] = [:]
    private var _registeredAssets: [String] = []
    private var _nextID: Int = 100

    init(
        layers: [MockLayerProxy] = [],
        userProperties: [String: UserPropertyValue] = [:],
        initialConfigs: [String: ScriptValue] = [:]
    ) {
        self._layers = layers
        self._userProperties = userProperties
        self._initialConfigs = initialConfigs
    }

    var registeredAssets: [String] { lock.withLock { _registeredAssets } }

    func sceneState() -> ScriptSceneState { lock.withLock { _sceneState } }
    func updateSceneState(_ state: ScriptSceneState) { lock.withLock { _sceneState = state } }

    func inputState() -> ScriptInputState { lock.withLock { _inputState } }
    func setInputState(_ state: ScriptInputState) { lock.withLock { _inputState = state } }

    func mediaState() -> ScriptMediaState { lock.withLock { _mediaState } }
    func setMediaState(_ state: ScriptMediaState) { lock.withLock { _mediaState = state } }

    var layerCount: Int { lock.withLock { _layers.count } }
    func layer(named name: String) -> (any ScriptLayerProxy)? {
        lock.withLock { _layers.first { $0.name == name } }
    }
    func layer(at index: Int) -> (any ScriptLayerProxy)? {
        lock.withLock { _layers.indices.contains(index) ? _layers[index] : nil }
    }
    func allLayerNames() -> [String] {
        lock.withLock { _layers.map(\.name) }
    }
    func userPropertiesSnapshot() -> [String: UserPropertyValue] {
        lock.withLock { _userProperties }
    }
    func registerAsset(_ path: String) {
        lock.withLock { _registeredAssets.append(path) }
    }
    func initialLayerConfig(named name: String) -> ScriptValue {
        lock.withLock { _initialConfigs[name] ?? .null }
    }
    func initialLayerConfig(at index: Int) -> ScriptValue {
        lock.withLock {
            guard _layers.indices.contains(index) else { return .null }
            return _initialConfigs[_layers[index].name] ?? .null
        }
    }
    func createLayer(config: [String: ScriptValue]) -> (any ScriptLayerProxy)? {
        lock.withLock {
            let id = _nextID
            _nextID += 1
            let name = config["name"]?.stringValue ?? "Layer \(id)"
            let visible = config["visible"]?.boolValue ?? true
            let layer = MockLayerProxy(id: id, name: name, visible: visible)
            _layers.append(layer)
            return layer
        }
    }
    func sortLayer(_ layer: any ScriptLayerProxy, index: Int) {
        lock.withLock {
            guard let from = _layers.firstIndex(where: { $0.id == layer.id }) else { return }
            let moved = _layers.remove(at: from)
            let clamped = max(0, min(index, _layers.count))
            _layers.insert(moved, at: clamped)
        }
    }
}

private final class MockStorageBackend: ScriptLocalStorageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var globalData: [String: ScriptValue] = [:]
    private var screenData: [String: ScriptValue] = [:]

    func getValue(forKey key: String, location: ScriptStorageLocation) -> ScriptValue? {
        lock.withLock {
            location == .global ? globalData[key] : screenData[key]
        }
    }

    func setValue(_ value: ScriptValue, forKey key: String, location: ScriptStorageLocation) {
        lock.withLock {
            if location == .global {
                globalData[key] = value
            } else {
                screenData[key] = value
            }
        }
    }

    func removeValue(forKey key: String, location: ScriptStorageLocation) {
        lock.withLock {
            if location == .global {
                _ = globalData.removeValue(forKey: key)
            } else {
                _ = screenData.removeValue(forKey: key)
            }
        }
    }

    func clear(location: ScriptStorageLocation?) {
        lock.withLock {
            switch location {
            case .global: globalData.removeAll()
            case .screen: screenData.removeAll()
            case nil:
                globalData.removeAll()
                screenData.removeAll()
            }
        }
    }
}

// MARK: - Tests

final class KabeScriptTests: XCTestCase {
    func testVec2Vec3Vec4MathPrecision() {
        let engine = SceneScriptEngine()
        let result = engine.evaluateGlobal("""
        (function() {
            const v2a = new Vec2(3, 4);
            const v2b = new Vec2('1 2');
            const v2Add = v2a.add(v2b);
            const v2Sub = v2a.subtract(1);
            const v2Norm = v2a.normalize();
            const v2Ref = new Vec2(1, -1).reflect(new Vec2(0, 1));
            const v2Cross = new Vec2(1, 0).cross(new Vec2(0, 1));

            const v3a = new Vec3(1, 2, 3);
            v3a.r = 2; // aliases x
            const v3b = new Vec3(4, 5, 6);
            const v3Cross = new Vec3(1, 0, 0).cross(new Vec3(0, 1, 0));
            const v3Mix = new Vec3(0, 0, 0).mix(new Vec3(10, 20, 30), 0.25);
            const v3Smooth = new Vec3(0.5, 0, 1).smoothStep(0, 1);
            const v3Abs = new Vec3(-3, 4, -5).abs();
            const v3Min = v3a.min(v3b);
            const v3Max = v3a.max(v3b);

            const v4a = new Vec4(1, 2, 3, 4);
            v4a.a = 0.5;
            const v4Div = v4a.divide(2);
            const v4Copy = v4a.copy();

            return {
                v2Len: v2a.length(),
                v2LenSqr: v2a.lengthSqr(),
                v2Add: v2Add.toString(),
                v2SubX: v2Sub.x,
                v2SubY: v2Sub.y,
                v2NormLen: v2Norm.length(),
                v2RefX: v2Ref.x,
                v2RefY: v2Ref.y,
                v2Cross: v2Cross,
                v3x: v3a.x,
                v3Dot: v3a.dot(v3b),
                v3CrossZ: v3Cross.z,
                v3MixX: v3Mix.x,
                v3MixY: v3Mix.y,
                v3MixZ: v3Mix.z,
                v3SmoothX: v3Smooth.x,
                v3AbsX: v3Abs.x,
                v3MinZ: v3Min.z,
                v3MaxX: v3Max.x,
                v3Equals: v3a.equals(new Vec3(2, 2, 3)),
                v4w: v4a.w,
                v4DivW: v4Div.w,
                v4CopyEq: v4Copy.equals(v4a),
                zeroNormIsNaN: Number.isNaN(new Vec3(0, 0, 0).normalize().x)
            };
        })()
        """)

        guard case .object(let dict) = result else {
            return XCTFail("Expected object result, got \(result)")
        }
        XCTAssertEqual(dict["v2Len"]?.numberValue ?? -1, 5.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v2LenSqr"]?.numberValue ?? -1, 25.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v2Add"], .string("4 6"))
        XCTAssertEqual(dict["v2SubX"], .number(2))
        XCTAssertEqual(dict["v2SubY"], .number(3))
        XCTAssertEqual(dict["v2NormLen"]?.numberValue ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v2RefX"]?.numberValue ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v2RefY"]?.numberValue ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v2Cross"]?.numberValue ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v3x"], .number(2))
        XCTAssertEqual(dict["v3Dot"], .number(36))
        XCTAssertEqual(dict["v3CrossZ"]?.numberValue ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v3MixX"]?.numberValue ?? -1, 2.5, accuracy: 1e-9)
        XCTAssertEqual(dict["v3MixY"]?.numberValue ?? -1, 5.0, accuracy: 1e-9)
        XCTAssertEqual(dict["v3MixZ"]?.numberValue ?? -1, 7.5, accuracy: 1e-9)
        XCTAssertEqual(dict["v3SmoothX"]?.numberValue ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(dict["v3AbsX"], .number(3))
        XCTAssertEqual(dict["v3MinZ"], .number(3))
        XCTAssertEqual(dict["v3MaxX"], .number(4))
        XCTAssertEqual(dict["v3Equals"], .bool(true))
        XCTAssertEqual(dict["v4w"], .number(0.5))
        XCTAssertEqual(dict["v4DivW"], .number(0.25))
        XCTAssertEqual(dict["v4CopyEq"], .bool(true))
        XCTAssertEqual(dict["zeroNormIsNaN"], .bool(true))
    }

    func testMat4WEMathWEColorAndWEVector() {
        let engine = SceneScriptEngine()
        let result = engine.evaluateGlobal("""
        (function() {
            const t = Mat4.translation(new Vec3(10, 20, 30));
            const s = Mat4.scale(new Vec3(2, 2, 2));
            const r = Mat4.rotation(Math.PI / 2, new Vec3(0, 0, 1));
            const ts = Mat4.multiply(t, s);
            const p1 = ts.multiplyVec3(new Vec3(1, 2, 3));
            const p2 = r.multiplyVec3(new Vec3(1, 0, 0));

            const rad = 180 * WEMath.deg2rad;
            const deg = (Math.PI / 2) * WEMath.rad2deg;
            const sm = WEMath.smoothStep(0, 10, 5);
            const mx = WEMath.mix(10, 20, 0.3);
            const cl = WEMath.clamp(15, 0, 10);

            const rgb = new Vec3(0.8, 0.4, 0.2);
            const hsv = WEColor.rgb2hsv(rgb);
            const back = WEColor.hsv2rgb(hsv);
            const normCol = WEColor.normalizeColor(new Vec3(255, 127.5, 0));
            const expCol = WEColor.expandColor(new Vec3(1, 0.5, 0));

            const av = WEVector.angleVector2(90);
            const va = WEVector.vectorAngle2(new Vec2(0, 1));

            return {
                p1,
                p2,
                rad,
                deg,
                sm,
                mx,
                cl,
                back,
                normCol,
                expCol,
                av,
                va
            };
        })()
        """)

        guard case .object(let dict) = result else {
            return XCTFail("Expected object result, got \(result)")
        }
        let p1 = dict["p1"]!.vec3Value!
        XCTAssertEqual(p1.x, 12.0, accuracy: 1e-9)
        XCTAssertEqual(p1.y, 24.0, accuracy: 1e-9)
        XCTAssertEqual(p1.z, 36.0, accuracy: 1e-9)

        let p2 = dict["p2"]!.vec3Value!
        XCTAssertEqual(p2.x, 0.0, accuracy: 1e-9)
        XCTAssertEqual(p2.y, 1.0, accuracy: 1e-9)
        XCTAssertEqual(p2.z, 0.0, accuracy: 1e-9)

        XCTAssertEqual(dict["rad"]?.numberValue ?? 0, .pi, accuracy: 1e-9)
        XCTAssertEqual(dict["deg"]?.numberValue ?? 0, 90.0, accuracy: 1e-9)
        XCTAssertEqual(dict["sm"]?.numberValue ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(dict["mx"]?.numberValue ?? 0, 13.0, accuracy: 1e-9)
        XCTAssertEqual(dict["cl"]?.numberValue ?? 0, 10.0, accuracy: 1e-9)

        let back = dict["back"]!.vec3Value!
        XCTAssertEqual(back.x, 0.8, accuracy: 1e-6)
        XCTAssertEqual(back.y, 0.4, accuracy: 1e-6)
        XCTAssertEqual(back.z, 0.2, accuracy: 1e-6)

        let normCol = dict["normCol"]!.vec3Value!
        XCTAssertEqual(normCol.x, 1.0, accuracy: 1e-9)
        XCTAssertEqual(normCol.y, 0.5, accuracy: 1e-9)
        XCTAssertEqual(normCol.z, 0.0, accuracy: 1e-9)

        let expCol = dict["expCol"]!.vec3Value!
        XCTAssertEqual(expCol.x, 255.0, accuracy: 1e-9)
        XCTAssertEqual(expCol.y, 127.5, accuracy: 1e-9)
        XCTAssertEqual(expCol.z, 0.0, accuracy: 1e-9)

        let av = dict["av"]!.vec2Value!
        XCTAssertEqual(av.x, 0.0, accuracy: 1e-9)
        XCTAssertEqual(av.y, 1.0, accuracy: 1e-9)
        XCTAssertEqual(dict["va"]?.numberValue ?? 0, 90.0, accuracy: 1e-9)
    }

    func testPropertyBindingScriptAndScopeIsolation() {
        let engine = SceneScriptEngine()

        let scriptA = engine.loadScript("""
        'use strict';

        export var scriptProperties = createScriptProperties()
            .addSlider({ name: 'speed', title: 'Speed', value: 2.0 })
            .addColor({ name: 'tint', title: 'Tint', value: new Vec3(1, 0, 0) })
            .finish();

        let accumulator = 0;

        export function init(value) {
            accumulator = 10;
            return value.add(new Vec3(1, 0, 0));
        }

        export function update(value) {
            accumulator += engine.frametime * scriptProperties.speed;
            return value.add(new Vec3(accumulator, 0, 0));
        }
        """, id: "bindingA", scriptPropertyOverrides: ["speed": .number(4.0)])

        let scriptB = engine.loadScript("""
        'use strict';
        // Same top-level variable name `accumulator` must not collide with bindingA
        let accumulator = 100;
        export function update(value) {
            accumulator += 5;
            return value + accumulator;
        }
        """, id: "bindingB")

        XCTAssertTrue(scriptA.isValid)
        XCTAssertTrue(scriptB.isValid)
        XCTAssertEqual(scriptA.scriptProperties["speed"], .number(4.0))

        let initVal = scriptA.evaluateInit(.vec3(10, 20, 30))
        XCTAssertEqual(initVal, .vec3(11, 20, 30))

        engine.tick(deltaTime: 0.5)
        let frame1A = scriptA.evaluateUpdate(.vec3(10, 20, 30))
        // accumulator = 10 + 0.5 * 4.0 = 12
        XCTAssertEqual(frame1A, .vec3(22, 20, 30))

        let frame1B = scriptB.evaluateUpdate(.number(1))
        XCTAssertEqual(frame1B, .number(106))

        engine.tick(deltaTime: 0.25)
        let frame2A = scriptA.evaluateUpdate(.vec3(10, 20, 30))
        // accumulator = 12 + 0.25 * 4.0 = 13
        XCTAssertEqual(frame2A, .vec3(23, 20, 30))

        let frame2B = scriptB.evaluateUpdate(.number(1))
        XCTAssertEqual(frame2B, .number(111))
    }

    func testUserPropertiesDynamicUpdateAndNotification() {
        let host = MockSceneHost(userProperties: [
            "glowSpeed": .number(1.5),
            "accent": .color(r: 0.2, g: 0.4, b: 0.8),
        ])
        let engine = SceneScriptEngine(host: host)

        let script = engine.loadScript("""
        'use strict';
        let activeSpeed = engine.userProperties.glowSpeed;
        let lastChangedColor = null;

        export function applyUserProperties(changed) {
            if (changed.glowSpeed !== undefined) {
                activeSpeed = changed.glowSpeed;
            }
            if (changed.accent !== undefined) {
                lastChangedColor = changed.accent;
            }
        }

        export function update(value) {
            return {
                speedFromEngine: engine.userProperties.glowSpeed,
                speedFromCallback: activeSpeed,
                color: lastChangedColor ? lastChangedColor : engine.userProperties.accent
            };
        }
        """, id: "userProps")

        let initial = script.evaluateUpdate(.null)
        if case .object(let d) = initial {
            XCTAssertEqual(d["speedFromEngine"], .number(1.5))
            XCTAssertEqual(d["speedFromCallback"], .number(1.5))
            XCTAssertEqual(d["color"], .vec3(0.2, 0.4, 0.8))
        } else {
            XCTFail("Expected object")
        }

        engine.updateUserProperties([
            "glowSpeed": .number(5.0),
            "accent": .color(r: 1.0, g: 0.0, b: 0.5),
        ])

        let updated = script.evaluateUpdate(.null)
        if case .object(let d) = updated {
            XCTAssertEqual(d["speedFromEngine"], .number(5.0))
            XCTAssertEqual(d["speedFromCallback"], .number(5.0))
            XCTAssertEqual(d["color"], .vec3(1.0, 0.0, 0.5))
        } else {
            XCTFail("Expected object")
        }
    }

    func testAudioBuffers16_32_64() {
        let engine = SceneScriptEngine()
        let script = engine.loadScript("""
        'use strict';
        const audio16 = engine.registerAudioBuffers(16);
        const audio32 = engine.registerAudioBuffers(32);
        const audio64 = engine.registerAudioBuffers(64);

        export function update() {
            return {
                len16: audio16.left.length,
                len32: audio32.right.length,
                len64: audio64.average.length,
                l16_0: audio16.left[0],
                r16_0: audio16.right[0],
                a16_0: audio16.average[0],
                a32_15: audio32.average[15],
                a64_63: audio64.average[63]
            };
        }
        """, id: "audioScript")

        var left16 = Array(repeating: Float(0), count: 16)
        var right16 = Array(repeating: Float(0), count: 16)
        left16[0] = 0.8
        right16[0] = 0.4

        var left32 = Array(repeating: Float(0), count: 32)
        var right32 = Array(repeating: Float(0), count: 32)
        left32[15] = 0.6
        right32[15] = 0.2

        var left64 = Array(repeating: Float(0), count: 64)
        var right64 = Array(repeating: Float(0), count: 64)
        left64[63] = 1.0
        right64[63] = 0.5

        let snapshot = AudioSpectrumSnapshot(
            left16: left16,
            right16: right16,
            left32: left32,
            right32: right32,
            left64: left64,
            right64: right64,
            rmsLeft: 0.5,
            rmsRight: 0.4,
            peak: 1.0,
            timestamp: 1.0
        )

        engine.updateAudioSpectrum(snapshot)
        let res = script.evaluateUpdate(.null)

        guard case .object(let d) = res else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(d["len16"], .number(16))
        XCTAssertEqual(d["len32"], .number(32))
        XCTAssertEqual(d["len64"], .number(64))
        XCTAssertEqual(d["l16_0"]?.numberValue ?? -1, 0.8, accuracy: 1e-6)
        XCTAssertEqual(d["r16_0"]?.numberValue ?? -1, 0.4, accuracy: 1e-6)
        XCTAssertEqual(d["a16_0"]?.numberValue ?? -1, 0.6, accuracy: 1e-6)
        XCTAssertEqual(d["a32_15"]?.numberValue ?? -1, 0.4, accuracy: 1e-6)
        XCTAssertEqual(d["a64_63"]?.numberValue ?? -1, 0.75, accuracy: 1e-6)
    }

    func testThisSceneGetLayerThisLayerThisEffectAndAnimations() {
        let blurEffect = MockEffectProxy(name: "Blur", properties: ["strength": .number(0.25)])
        let idleAnim = MockAnimationProxy(name: "Idle", frameCount: 120)
        let bgLayer = MockLayerProxy(id: 1, name: "Background", origin: SIMD3<Double>(0, 0, 0))
        let cloudsLayer = MockLayerProxy(
            id: 2,
            name: "Clouds",
            origin: SIMD3<Double>(100, 200, 0),
            visible: true,
            alpha: 0.8,
            text: "Hello",
            parent: bgLayer,
            effects: [blurEffect],
            animations: [idleAnim]
        )
        let host = MockSceneHost(layers: [bgLayer, cloudsLayer])
        let engine = SceneScriptEngine(host: host)

        let script = engine.loadScript("""
        'use strict';
        export function update(value) {
            const bg = thisScene.getLayer('Background');
            bg.origin = new Vec3(50, 60, 0);

            let pos = thisLayer.origin;
            pos.x += 25;
            thisLayer.origin = pos;
            thisLayer.alpha = 0.5;
            thisLayer.text = 'Updated';

            const fx = thisLayer.getEffect('Blur');
            fx.visible = false;
            fx.strength = 0.9;

            const anim = thisLayer.getAnimation('Idle');
            anim.play();
            anim.rate = 2.0;
            anim.frame = 42;

            thisScene.fov = 75;
            thisScene.clearcolor = new Vec3(0.1, 0.2, 0.3);

            return thisEffect === fx && thisObject === fx && thisLayer.getParent().name === 'Background';
        }
        """, id: "layerScript", layer: cloudsLayer, effect: blurEffect)

        let res = script.evaluateUpdate(.bool(false))
        XCTAssertEqual(res, .bool(true))
        XCTAssertEqual(bgLayer.origin, SIMD3<Double>(50, 60, 0))
        XCTAssertEqual(cloudsLayer.origin, SIMD3<Double>(125, 200, 0))
        XCTAssertEqual(cloudsLayer.alpha, 0.5, accuracy: 1e-9)
        XCTAssertEqual(cloudsLayer.text, "Updated")
        XCTAssertFalse(blurEffect.visible)
        XCTAssertEqual(blurEffect.getProperty("strength"), .number(0.9))
        XCTAssertTrue(idleAnim.isPlaying)
        XCTAssertEqual(idleAnim.rate, 2.0, accuracy: 1e-9)
        XCTAssertEqual(idleAnim.frame, 42.0, accuracy: 1e-9)
        XCTAssertEqual(host.sceneState().fov, 75.0, accuracy: 1e-9)
        XCTAssertEqual(host.sceneState().clearColor, SIMD3<Double>(0.1, 0.2, 0.3))
    }

    func testDeterministicTimersSetTimeoutAndSetInterval() {
        let engine = SceneScriptEngine()

        let script = engine.loadScript("""
        'use strict';
        let timeoutFired = false;
        let canceledFired = false;
        let intervalCount = 0;
        let extraArgSum = 0;

        const t1 = engine.setTimeout(function(a, b) {
            timeoutFired = true;
            extraArgSum = a + b;
        }, 100, 7, 8);

        const tCanceled = engine.setTimeout(function() {
            canceledFired = true;
        }, 50);
        engine.clearTimeout(tCanceled);

        const iv = engine.setInterval(function() {
            intervalCount += 1;
            if (intervalCount >= 3) {
                engine.clearInterval(iv);
            }
        }, 100);

        export function update() {
            return {
                timeoutFired,
                canceledFired,
                intervalCount,
                extraArgSum,
                runtime: engine.runtime
            };
        }
        """, id: "timers")

        engine.tick(deltaTime: 0.05) // 50ms: tCanceled would have fired, t1/iv not yet
        if case .object(let d1) = script.evaluateUpdate(.null) {
            XCTAssertEqual(d1["timeoutFired"], .bool(false))
            XCTAssertEqual(d1["canceledFired"], .bool(false))
            XCTAssertEqual(d1["intervalCount"], .number(0))
        } else {
            XCTFail("Expected object")
        }

        engine.tick(deltaTime: 0.05) // 100ms: t1 fires, iv fires #1
        if case .object(let d2) = script.evaluateUpdate(.null) {
            XCTAssertEqual(d2["timeoutFired"], .bool(true))
            XCTAssertEqual(d2["canceledFired"], .bool(false))
            XCTAssertEqual(d2["intervalCount"], .number(1))
            XCTAssertEqual(d2["extraArgSum"], .number(15))
        } else {
            XCTFail("Expected object")
        }

        engine.tick(deltaTime: 0.40) // 500ms: iv fires #2 and #3 then clears itself
        if case .object(let d3) = script.evaluateUpdate(.null) {
            XCTAssertEqual(d3["intervalCount"], .number(3))
            XCTAssertEqual(d3["runtime"]?.numberValue ?? 0, 0.5, accuracy: 1e-9)
        } else {
            XCTFail("Expected object")
        }
    }

    func testSharedAndLocalStorage() {
        let backend = MockStorageBackend()
        let engine = SceneScriptEngine(configuration: .init(localStorageBackend: backend))

        let writer = engine.loadScript("""
        'use strict';
        shared.counter = 41;
        localStorage.set('theme', 'dark', localStorage.LOCATION_GLOBAL);
        localStorage.set('theme', 'neon', localStorage.LOCATION_SCREEN);
        localStorage.set('temp', 123);
        localStorage.delete('temp');

        export function update() {
            shared.counter += 1;
            return shared.counter;
        }
        """, id: "writer")

        let reader = engine.loadScript("""
        'use strict';
        export function update() {
            return {
                sharedCounter: shared.counter,
                globalTheme: localStorage.get('theme', localStorage.LOCATION_GLOBAL),
                screenTheme: localStorage.get('theme', localStorage.LOCATION_SCREEN),
                deletedTemp: localStorage.get('temp') === undefined
            };
        }
        """, id: "reader")

        XCTAssertEqual(writer.evaluateUpdate(.null), .number(42))
        if case .object(let d) = reader.evaluateUpdate(.null) {
            XCTAssertEqual(d["sharedCounter"], .number(42))
            XCTAssertEqual(d["globalTheme"], .string("dark"))
            XCTAssertEqual(d["screenTheme"], .string("neon"))
            XCTAssertEqual(d["deletedTemp"], .bool(true))
        } else {
            XCTFail("Expected object")
        }

        XCTAssertEqual(backend.getValue(forKey: "theme", location: .global), .string("dark"))
        XCTAssertEqual(backend.getValue(forKey: "theme", location: .screen), .string("neon"))

        _ = engine.evaluateGlobal("localStorage.clear(localStorage.LOCATION_SCREEN);")
        XCTAssertNil(backend.getValue(forKey: "theme", location: .screen))
        XCTAssertEqual(backend.getValue(forKey: "theme", location: .global), .string("dark"))
    }

    func testInputAndLifecycleEventsCursorAndMedia() {
        let host = MockSceneHost()
        host.setInputState(ScriptInputState(
            cursorWorldPosition: SIMD3<Double>(10, 20, 30),
            cursorScreenPosition: SIMD2<Double>(0.25, 0.75),
            cursorLeftDown: true
        ))
        let engine = SceneScriptEngine(host: host)

        let script = engine.loadScript("""
        'use strict';
        let events = [];

        export function cursorMove(e) { events.push('move:' + e.screenPosition.x); }
        export function cursorDown(e) { events.push('down:' + e.button); }
        export function cursorUp(e) { events.push('up:' + e.button); }
        export function cursorEnter(e) { events.push('enter'); }
        export function cursorLeave(e) { events.push('leave'); }
        export function mediaStatusChanged(e) { events.push('mediaStatus:' + e.state); }
        export function mediaPropertiesChanged(e) { events.push('mediaProps:' + e.title); }
        export function mediaThumbnailChanged(e) { events.push('mediaThumb:' + e.primaryColor.x); }

        export function update() {
            return {
                worldX: input.cursorWorldPosition.x,
                screenY: input.cursorScreenPosition.y,
                leftDown: input.cursorLeftDown,
                events: events.slice()
            };
        }
        """, id: "events")

        engine.dispatchCursorEnter(ScriptCursorEvent())
        engine.dispatchCursorMove(ScriptCursorEvent(worldPosition: SIMD3<Double>(1, 2, 3), screenPosition: SIMD2<Double>(0.5, 0.5), button: 0))
        engine.dispatchCursorDown(ScriptCursorEvent(button: 1))
        engine.dispatchCursorUp(ScriptCursorEvent(button: 1))
        engine.dispatchCursorLeave(ScriptCursorEvent())
        engine.dispatchMediaStatusChanged(ScriptMediaStatusEvent(enabled: true, state: .playing))
        engine.dispatchMediaPropertiesChanged(ScriptMediaPropertiesEvent(title: "Nier", artist: "Keiichi Okabe"))
        engine.dispatchMediaThumbnailChanged(ScriptMediaThumbnailEvent(hasThumbnail: true, primaryColor: SIMD3<Double>(0.9, 0.1, 0.2)))

        guard case .object(let d) = script.evaluateUpdate(.null) else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(d["worldX"], .number(10))
        XCTAssertEqual(d["screenY"], .number(0.75))
        XCTAssertEqual(d["leftDown"], .bool(true))
        XCTAssertEqual(d["events"], .array([
            .string("enter"),
            .string("move:0.5"),
            .string("down:1"),
            .string("up:1"),
            .string("leave"),
            .string("mediaStatus:1"),
            .string("mediaProps:Nier"),
            .string("mediaThumb:0.9"),
        ]))
    }

    func testExceptionIsolationAndConsoleLogging() {
        let engine = SceneScriptEngine()

        let syntaxBroken = engine.loadScript("""
        export function update( { broken syntax
        """, id: "syntaxBroken")

        let runtimeBroken = engine.loadScript("""
        'use strict';
        export function update(value) {
            console.warn('about to throw');
            throw new Error('boom inside update');
        }
        """, id: "runtimeBroken")

        let healthy = engine.loadScript("""
        'use strict';
        export function update(value) {
            console.log('healthy tick');
            return value * 2;
        }
        """, id: "healthy")

        XCTAssertFalse(syntaxBroken.isValid)
        XCTAssertNotNil(syntaxBroken.lastError)

        // Broken script returns input fallback safely without crashing
        let fallback = runtimeBroken.evaluateUpdate(.number(42))
        XCTAssertEqual(fallback, .number(42))
        XCTAssertNotNil(runtimeBroken.lastError)

        // Healthy sibling script keeps executing normally
        XCTAssertEqual(healthy.evaluateUpdate(.number(21)), .number(42))
        XCTAssertTrue(engine.logs.contains { $0.level == .error && $0.scriptID == "syntaxBroken" })
        XCTAssertTrue(engine.logs.contains { $0.level == .error && $0.scriptID == "runtimeBroken" })
        XCTAssertTrue(engine.logs.contains { $0.level == .warning && $0.message == "about to throw" })
        XCTAssertTrue(engine.logs.contains { $0.level == .info && $0.message == "healthy tick" })
    }

    func testPreprocessorIgnoresExportInsideStringsAndComments() {
        let engine = SceneScriptEngine()
        let script = engine.loadScript("""
        'use strict';
        // export function fake() {}
        /* export const fake2 = 1; */
        const msg = "export function notExported() {}";
        export function update() {
            return msg;
        }
        """, id: "preprocessorStrings")

        XCTAssertTrue(script.isValid)
        XCTAssertEqual(script.evaluateUpdate(.null), .string("export function notExported() {}"))
    }

    func testEngineEnvironmentAndPrepopulatedAudioRegistration() {
        let engine = SceneScriptEngine(configuration: .init(
            screenResolution: SIMD2<Double>(2560, 1440),
            canvasSize: SIMD2<Double>(1280, 720),
            isWallpaper: true,
            isDesktopDevice: true,
            isRunningInEditor: true
        ))

        var l16 = Array(repeating: Float(0), count: 16)
        var r16 = Array(repeating: Float(0), count: 16)
        l16[2] = 0.9
        r16[2] = 0.3
        engine.updateAudioSpectrum(AudioSpectrumSnapshot(
            left16: l16,
            right16: r16,
            left32: Array(repeating: 0, count: 32),
            right32: Array(repeating: 0, count: 32),
            left64: Array(repeating: 0, count: 64),
            right64: Array(repeating: 0, count: 64),
            rmsLeft: 0.4,
            rmsRight: 0.2,
            peak: 0.9,
            timestamp: 0.5
        ))

        let script = engine.loadScript("""
        'use strict';
        const audio = engine.registerAudioBuffers(16);
        export function update() {
            return {
                res: engine.screenResolution,
                canvas: engine.canvasSize,
                isWall: engine.isWallpaper(),
                isDesk: engine.isDesktopDevice(),
                isEdit: engine.isRunningInEditor(),
                avg2: audio.average[2]
            };
        }
        """, id: "envAudio")

        guard case .object(let d) = script.evaluateUpdate(.null) else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(d["res"], .vec2(2560, 1440))
        XCTAssertEqual(d["canvas"], .vec2(1280, 720))
        XCTAssertEqual(d["isWall"], .bool(true))
        XCTAssertEqual(d["isDesk"], .bool(true))
        XCTAssertEqual(d["isEdit"], .bool(true))
        XCTAssertEqual(d["avg2"]?.numberValue ?? -1, 0.6, accuracy: 1e-6)
    }

    func testESModuleExportVariationsAndLegacyScripts() {
        let engine = SceneScriptEngine()

        let namedExports = engine.loadScript("""
        import { Vec2 } from 'scenescript';
        const factor = 3;
        function compute(v) { return v * factor; }
        export { compute as update };
        export const extra = 99;
        """, id: "namedExports")
        XCTAssertTrue(namedExports.isValid)
        XCTAssertEqual(namedExports.evaluateUpdate(.number(7)), .number(21))

        let legacy = engine.loadScript("""
        function init(v) { return v + 10; }
        function update(v) { return v + 1; }
        """, id: "legacyNoExport")
        XCTAssertTrue(legacy.isValid)
        XCTAssertEqual(legacy.evaluateInit(.number(5)), .number(15))
        XCTAssertEqual(legacy.evaluateUpdate(.number(15)), .number(16))
    }

    func testConcurrentSendableAccess() async {
        let engine = SceneScriptEngine()
        let script = engine.loadScript("""
        'use strict';
        export function update(v) {
            return v + 1;
        }
        """, id: "concurrent")

        await withTaskGroup(of: Double?.self) { group in
            for i in 0..<20 {
                group.addTask {
                    engine.tick(deltaTime: 0.001)
                    return script.evaluateUpdate(.number(Double(i))).numberValue
                }
            }
            var results: [Double] = []
            for await val in group {
                if let val { results.append(val) }
            }
            XCTAssertEqual(results.count, 20)
        }
    }

    func testTargetedLayerCursorEventsAndCursorClick() {
        let layerA = MockLayerProxy(id: 101, name: "ButtonA")
        let layerB = MockLayerProxy(id: 102, name: "ButtonB")
        let layerC = MockLayerProxy(id: 103, name: "StaticLayer")
        let host = MockSceneHost(layers: [layerA, layerB, layerC])

        let engine = SceneScriptEngine(host: host)

        let scriptA = engine.loadScript("""
        'use strict';
        let log = [];
        export function cursorEnter(e) { log.push('A:enter'); }
        export function cursorLeave(e) { log.push('A:leave'); }
        export function cursorDown(e) { log.push('A:down:' + e.button); }
        export function cursorUp(e) { log.push('A:up:' + e.button); }
        export function cursorClick(e) { log.push('A:click:' + e.screenPosition.x); }
        export function cursorMove(e) { log.push('A:move'); }
        export function update() { return log.slice(); }
        """, id: "scriptA", layer: layerA)

        let scriptB = engine.loadScript("""
        'use strict';
        let log = [];
        export function cursorEnter(e) { log.push('B:enter'); }
        export function cursorClick(e) { log.push('B:click'); }
        export function update() { return log.slice(); }
        """, id: "scriptB", layer: layerB)

        let scriptStatic = engine.loadScript("""
        'use strict';
        export function update(v) { return v; }
        """, id: "scriptStatic", layer: layerC)

        let scriptGlobal = engine.loadScript("""
        'use strict';
        let log = [];
        export function cursorDown(e) { log.push('G:down'); }
        export function cursorUp(e) { log.push('G:up'); }
        export function cursorClick(e) { log.push('G:click'); }
        export function update() { return log.slice(); }
        """, id: "scriptGlobal")

        XCTAssertTrue(scriptA.isValid)
        XCTAssertTrue(scriptB.isValid)
        XCTAssertTrue(scriptStatic.isValid)
        XCTAssertTrue(scriptGlobal.isValid)
        XCTAssertTrue(engine.hasCursorHandlers(forLayerID: 101))
        XCTAssertTrue(engine.hasCursorHandlers(forLayerID: 102))
        XCTAssertFalse(engine.hasCursorHandlers(forLayerID: 103))
        XCTAssertFalse(engine.hasCursorHandlers(forLayerID: 999))

        let evtA = ScriptCursorEvent(worldPosition: SIMD3(10, 20, 0), screenPosition: SIMD2(42, 64), button: 0)
        engine.dispatchCursorEnter(evtA, layerID: 101)
        engine.dispatchCursorDown(evtA, layerID: 101)
        engine.dispatchCursorUp(evtA, layerID: 101)
        engine.dispatchCursorClick(evtA, layerID: 101)
        engine.dispatchCursorLeave(evtA, layerID: 101)

        let evtB = ScriptCursorEvent(worldPosition: SIMD3(80, 20, 0), screenPosition: SIMD2(120, 64), button: 0)
        engine.dispatchCursorEnter(evtB, layerName: "ButtonB")
        engine.dispatchCursorClick(evtB, layerName: "ButtonB")

        // Unbound scene cursor dispatch only hits unbound scripts (scriptGlobal).
        engine.dispatchSceneCursorDown(evtA)
        engine.dispatchSceneCursorUp(evtA)

        // Global move still reaches scripts that export cursorMove.
        engine.dispatchCursorMove(evtA)

        XCTAssertEqual(scriptA.evaluateUpdate(.null), .array([
            .string("A:enter"),
            .string("A:down:0"),
            .string("A:up:0"),
            .string("A:click:42"),
            .string("A:leave"),
            .string("A:move"),
        ]))
        XCTAssertEqual(scriptB.evaluateUpdate(.null), .array([
            .string("B:enter"),
            .string("B:click"),
        ]))
        XCTAssertEqual(scriptGlobal.evaluateUpdate(.null), .array([
            .string("G:down"),
            .string("G:up"),
        ]))

        // Calling cursorClick directly on an instance works too.
        scriptGlobal.cursorClick(evtA)
        XCTAssertEqual(scriptGlobal.evaluateUpdate(.null), .array([
            .string("G:down"),
            .string("G:up"),
            .string("G:click"),
        ]))
    }

    func testCachedLifecycleHandlesAndUpdateFastPathSkipStaticScripts() {
        let engine = SceneScriptEngine()
        let staticScript = engine.loadScript("""
        'use strict';
        export function init(value) { return value; }
        """, id: "staticInitOnly")
        let updatingScript = engine.loadScript("""
        'use strict';
        export function update(value) { return value + 1; }
        """, id: "updating")

        XCTAssertTrue(staticScript.isValid)
        XCTAssertFalse(staticScript.hasUpdate)
        XCTAssertNil(staticScript.updateFn)
        XCTAssertNotNil(staticScript.initFn)
        XCTAssertTrue(updatingScript.hasUpdate)
        XCTAssertNotNil(updatingScript.updateFn)
        XCTAssertEqual(engine.updateFastPathInstances.map(\.id), ["updating"])

        XCTAssertEqual(staticScript.evaluateUpdate(.number(41)), .number(41))
        XCTAssertNil(staticScript.evaluateUpdateIfReturned(.number(41)))
        XCTAssertEqual(updatingScript.evaluateUpdate(.number(41)), .number(42))

        engine.unloadScript(id: "updating")
        XCTAssertTrue(engine.updateFastPathInstances.isEmpty)
    }

    func testAudioBuffersReuseTypedBackingStoresAcrossSnapshots() {
        func snapshot(bassLeft: Float, bassRight: Float) -> AudioSpectrumSnapshot {
            var silent = AudioSpectrumSnapshot.silent
            silent.left16[0] = bassLeft
            silent.right16[0] = bassRight
            silent.left32[1] = bassLeft
            silent.right32[1] = bassRight
            silent.left64[2] = bassLeft
            silent.right64[2] = bassRight
            return silent
        }

        let engine = SceneScriptEngine()
        let script = engine.loadScript("""
        'use strict';
        const audio16 = engine.registerAudioBuffers(engine.AUDIO_RESOLUTION_16);
        const audio32 = engine.registerAudioBuffers(engine.AUDIO_RESOLUTION_32);
        const audio64 = engine.registerAudioBuffers(engine.AUDIO_RESOLUTION_64);
        const left16 = audio16.left;
        const right32 = audio32.right;
        const average64 = audio64.average;
        export function update() {
            return {
                same16: left16 === audio16.left,
                same32: right32 === audio32.right,
                same64: average64 === audio64.average,
                typed: audio16.left instanceof Float32Array && audio32.right instanceof Float32Array && audio64.average instanceof Float32Array,
                lengths: [audio16.left.length, audio32.right.length, audio64.average.length],
                l: audio16.left[0],
                r: audio16.right[0],
                a: audio16.average[0],
                a32: audio32.average[1],
                a64: audio64.average[2]
            };
        }
        """, id: "audioReuse")
        XCTAssertTrue(script.isValid)

        engine.updateAudioSpectrum(snapshot(bassLeft: 0.8, bassRight: 0.4))
        guard case .object(let first) = script.evaluateUpdate(.null) else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(first["same16"], .bool(true))
        XCTAssertEqual(first["same32"], .bool(true))
        XCTAssertEqual(first["same64"], .bool(true))
        XCTAssertEqual(first["typed"], .bool(true))
        XCTAssertEqual(first["lengths"], .array([.number(16), .number(32), .number(64)]))
        XCTAssertEqual(first["l"]?.numberValue ?? -1, 0.8, accuracy: 1e-6)
        XCTAssertEqual(first["r"]?.numberValue ?? -1, 0.4, accuracy: 1e-6)
        XCTAssertEqual(first["a"]?.numberValue ?? -1, 0.6, accuracy: 1e-6)
        XCTAssertEqual(first["a32"]?.numberValue ?? -1, 0.6, accuracy: 1e-6)
        XCTAssertEqual(first["a64"]?.numberValue ?? -1, 0.6, accuracy: 1e-6)

        engine.updateAudioSpectrum(snapshot(bassLeft: 0.2, bassRight: 0.0))
        guard case .object(let second) = script.evaluateUpdate(.null) else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(second["same16"], .bool(true))
        XCTAssertEqual(second["same32"], .bool(true))
        XCTAssertEqual(second["same64"], .bool(true))
        XCTAssertEqual(second["a"]?.numberValue ?? -1, 0.1, accuracy: 1e-6)
    }

    func testThisSceneEnumerateLayersAndTextureAnimationAccessors() {
        let texture = MockAnimationProxy(name: "Texture")
        let idle = MockAnimationProxy(name: "Idle")
        let blur = MockEffectProxy(name: "Blur")
        let first = MockLayerProxy(id: 1, name: "First")
        let second = MockLayerProxy(
            id: 2,
            name: "Second",
            effects: [blur],
            animations: [idle],
            textureAnimation: texture
        )
        let host = MockSceneHost(layers: [first, second])
        let engine = SceneScriptEngine(host: host)
        let script = engine.loadScript("""
        'use strict';
        export function update() {
            const layers = thisScene.enumerateLayers();
            return {
                count: layers.length,
                names: layers.map(function(layer) { return layer.name; }).join(','),
                texture: thisLayer.getTextureAnimation().name,
                animation: thisLayer.getAnimation('Idle').name,
                effect: thisLayer.getEffect('Blur').name
            };
        }
        """, id: "enumerate", layer: second)

        guard case .object(let result) = script.evaluateUpdate(.null) else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(result["count"], .number(2))
        XCTAssertEqual(result["names"], .string("First,Second"))
        XCTAssertEqual(result["texture"], .string("Texture"))
        XCTAssertEqual(result["animation"], .string("Idle"))
        XCTAssertEqual(result["effect"], .string("Blur"))
    }

    func testEngineRegisterAssetTimeOfDayLayerConfigAndVideoTexture() {
        let video = MockVideoTextureProxy(duration: 24.5)
        let dayLayer = MockLayerProxy(id: 1, name: "day", videoTexture: video)
        let nightLayer = MockLayerProxy(id: 2, name: "night")
        let host = MockSceneHost(
            layers: [dayLayer, nightLayer],
            initialConfigs: [
                "day": .object([
                    "id": .number(1),
                    "name": .string("day"),
                    "image": .string("models/day.json"),
                    "visible": .bool(true),
                ]),
            ]
        )
        let engine = SceneScriptEngine(host: host)
        engine.timeOfDayOverride = 0.5 // noon

        let script = engine.loadScript("""
        'use strict';
        const reg = engine.registerAsset('models/day h264.json');
        export function update() {
            const cfg1 = thisScene.getInitialLayerConfig('day');
            cfg1.name = 'day [H.264]';
            cfg1.visible = false;
            const cfg2 = thisScene.getInitialLayerConfig(0);
            const created = thisScene.createLayer(cfg1);
            thisScene.sortLayer(created, thisScene.getLayerIndex('day') + 1);

            const v = thisScene.getLayer('day').getVideoTexture();
            v.play();
            v.rate = 1.25;
            v.volume = 0.4;
            v.setCurrentTime(3.5);
            const playingAfterPlay = v.isPlaying();
            const timeAfterSeek = v.getCurrentTime();
            v.pause();
            const playingAfterPause = v.isPlaying();
            v.stop();

            return {
                reg: reg,
                tod: engine.timeOfDay,
                cfg2Name: cfg2.name,
                createdName: created.name,
                createdVisible: created.visible,
                createdIndexByProxy: thisScene.getLayerIndex(created),
                createdIndexByName: thisScene.getLayerIndex('day [H.264]'),
                duration: v.duration,
                rate: v.rate,
                volume: v.volume,
                playingAfterPlay: playingAfterPlay,
                timeAfterSeek: timeAfterSeek,
                playingAfterPause: playingAfterPause,
                timeAfterStop: v.getCurrentTime()
            };
        }
        """, id: "v2apis")
        XCTAssertTrue(script.isValid)

        guard case .object(let result) = script.evaluateUpdate(.null) else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(result["reg"], .string("models/day h264.json"))
        XCTAssertTrue(engine.registeredAssets.contains("models/day h264.json"))
        XCTAssertEqual(host.registeredAssets, ["models/day h264.json"])
        XCTAssertEqual(result["tod"]?.numberValue ?? -1, 0.5, accuracy: 1e-6)
        XCTAssertEqual(result["cfg2Name"], .string("day"))
        XCTAssertEqual(result["createdName"], .string("day [H.264]"))
        XCTAssertEqual(result["createdVisible"], .bool(false))
        XCTAssertEqual(result["createdIndexByProxy"], .number(1))
        XCTAssertEqual(result["createdIndexByName"], .number(1))
        XCTAssertEqual(result["duration"]?.numberValue ?? -1, 24.5, accuracy: 1e-6)
        XCTAssertEqual(result["rate"]?.numberValue ?? -1, 1.25, accuracy: 1e-6)
        XCTAssertEqual(result["volume"]?.numberValue ?? -1, 0.4, accuracy: 1e-6)
        XCTAssertEqual(result["playingAfterPlay"], .bool(true))
        XCTAssertEqual(result["timeAfterSeek"]?.numberValue ?? -1, 3.5, accuracy: 1e-6)
        XCTAssertEqual(result["playingAfterPause"], .bool(false))
        XCTAssertEqual(result["timeAfterStop"]?.numberValue ?? -1, 0.0, accuracy: 1e-6)
    }

}
