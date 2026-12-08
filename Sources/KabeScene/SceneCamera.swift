import Foundation
import KabeScript
import KabeShader
import simd

extension SceneScriptBridge {
    private static let numbers: [String: WritableKeyPath<ScriptSceneState, Double> & Sendable] = [
        "fov": \.fov, "nearz": \.nearZ, "farz": \.farZ, "bloomstrength": \.bloomStrength,
        "bloomthreshold": \.bloomThreshold, "camerashakeamplitude": \.cameraShakeAmplitude,
        "camerashakespeed": \.cameraShakeSpeed, "camerashakeroughness": \.cameraShakeRoughness,
        "cameraparallaxamount": \.cameraParallaxAmount, "cameraparallaxdelay": \.cameraParallaxDelay,
        "cameraparallaxmouseinfluence": \.cameraParallaxMouseInfluence
    ]
    private static let switches: [String: WritableKeyPath<ScriptSceneState, Bool> & Sendable] = [
        "bloom": \.bloom, "clearenabled": \.clearEnabled, "ortho": \.ortho,
        "cameraparallax": \.cameraParallax, "camerashake": \.cameraShake
    ]
    private static let vectors: [String: WritableKeyPath<ScriptSceneState, SIMD3<Double>> & Sendable] = [
        "clearcolor": \.clearColor, "ambientcolor": \.ambientColor, "skylightcolor": \.skylightColor,
        "eye": \.cameraEye, "center": \.cameraCenter, "up": \.cameraUp
    ]
    func sceneState() -> ScriptSceneState {
        var s = ScriptSceneState.default
        let g = general.fields, c = camera.fields
        s.ortho = g.get("orthogonalprojection", g["orthogonalprojection"] != nil || c.isEmpty)
        for (k, p) in Self.numbers { s[keyPath: p] = g.get(k, s[keyPath: p]) }
        for (k, p) in Self.switches { s[keyPath: p] = g.get(k, s[keyPath: p]) }
        for (k, p) in Self.vectors {
            s[keyPath: p] = SIMD3<Double>((c[k] ?? g[k]).flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>(s[keyPath: p]))
        }
        return s
    }
    func updateSceneState(_ state: ScriptSceneState) {
        let old = sceneState()
        for (k, p) in Self.numbers where old[keyPath: p] != state[keyPath: p] { general[k] = .number(state[keyPath: p]) }
        for (k, p) in Self.switches where old[keyPath: p] != state[keyPath: p] { general[k] = .bool(state[keyPath: p]) }
        for (k, p) in Self.vectors where old[keyPath: p] != state[keyPath: p] {
            let target = ["eye", "center", "up"].contains(k) ? camera : general
            target[k] = ShaderValue(.init(state[keyPath: p]))
        }
    }
}

public enum SceneAspectMode: Sendable { case fit, cover }

func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
    var m = matrix_identity_float4x4
    m.columns.3 = SIMD4(t, 1)
    return m
}
func scaling(_ s: SIMD3<Float>) -> simd_float4x4 { .init(diagonal: SIMD4(s, 1)) }

struct SceneCamera {
    var smoothed = SIMD2<Float>(repeating: 0.5)
    var view = matrix_identity_float4x4, projection = matrix_identity_float4x4
    var canvas = SIMD2<Float>(1920, 1080), parallax = SIMD2<Float>.zero
    private var mouseVec = SIMD2<Float>.zero, camPos = SIMD3<Float>.zero, parallaxAmount: Float = 0, parallaxOn = false
    private var mouseDelayTime: Float = 0, lastPointerInput = SIMD2<Float>(0.5, 0.5)

    mutating func update(
        state: ScriptSceneState, general: SceneFields, viewport: SIMD2<Float>,
        pointer: SIMD2<Float>, mode: SceneAspectMode, time: Double, dt: Double
    ) {
        let ortho = general["orthogonalprojection"]?.fields ?? [:]
        canvas = [max(1, ortho.get("width", viewport.x)), max(1, ortho.get("height", viewport.y))]
        let delay = Float(state.cameraParallaxDelay)
        if pointer != lastPointerInput {
            // A new input restarts the finite parallax delay ramp, matching the
            // reference implementation's time-based mouse interpolation.
            mouseDelayTime = 0
            lastPointerInput = pointer
        }
        mouseDelayTime = min(delay, mouseDelayTime + Float(max(0, dt)))
        let mouseBlend = delay > 0 ? mouseDelayTime / delay : 1
        smoothed += (pointer - smoothed) * mouseBlend
        parallaxAmount = Float(state.cameraParallaxAmount)
        parallaxOn = state.cameraParallax
        let mouseDelta = SIMD2<Float>(0.5 - smoothed.x, smoothed.y - 0.5)
        mouseVec = parallaxOn ? mouseDelta * canvas * Float(state.cameraParallaxMouseInfluence) : .zero
        parallax = mouseVec * parallaxAmount
        let near = Float(max(0.0001, state.nearZ)), far = max(near + 1, Float(state.farZ))
        let eye = SIMD3<Float>(state.cameraEye), center = SIMD3<Float>(state.cameraCenter)
        // In 2D scenes camera.eye is editor pan state; the runtime ortho camera is
        // positioned at the center of the ortho canvas. Perspective scenes use eye.
        camPos = state.ortho ? SIMD3(canvas * 0.5, 0) : eye
        let z = simd_length_squared(eye - center) > 1e-10 ? simd_normalize(eye - center) : [0, 0, 1]
        var x = simd_cross(SIMD3<Float>(state.cameraUp), z)
        if simd_length_squared(x) < 1e-10 { x = simd_cross(abs(z.x) < 0.9 ? [1, 0, 0] : [0, 1, 0], z) }
        x = simd_normalize(x)
        let y = simd_cross(z, x)
        let orientation = simd_float4x4(columns: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), [0, 0, 0, 1])).transpose
        if state.ortho {
            let zoom = max(0.01, Float(general.get("zoom", Double(1.0))))
            let ratio = viewport / canvas
            let extent = viewport / (mode == .fit ? min(ratio.x, ratio.y) : max(ratio.x, ratio.y))
            // In Wallpaper Engine 2D orthographic scenes, `camera.eye` stores the editor canvas pan
            // position rather than the runtime wallpaper framing; always frame the ortho canvas center.
            view = translation(-SIMD3(canvas * 0.5, 0))
            projection = scaling([2 * zoom / extent.x, 2 * zoom / extent.y, -1 / (2 * far)])
            projection.columns.3.z = 0.5
        } else {
            let f = 1 / tan(Float(min(179, max(1, state.fov))) * .pi / 360)
            view = orientation * translation(-eye)
            projection = .init(
                columns: (
                    [f * viewport.y / viewport.x, 0, 0, 0], [0, f, 0, 0],
                    [0, 0, far / (near - far), -1], [0, 0, near * far / (near - far), 0]
                ))
        }
        if state.cameraShake {
            let t = time * state.cameraShakeSpeed, r = max(0, state.cameraShakeRoughness)
            let offset = SIMD2<Float>(
                Float(sin(t * 5.1) + 0.35 * sin(t * r * 13)), Float(sin(t * 6.7) + 0.35 * sin(t * r * 19)))
            view = translation(SIMD3(offset * Float(state.cameraShakeAmplitude), 0)) * view
        }
    }
    func worldPointer(_ pointer: SIMD2<Float>) -> SIMD3<Float> {
        let inverse = (projection * view).inverse, xy = pointer * 2 - 1
        let a = inverse * SIMD4(xy.x, xy.y, 0, 1), b = inverse * SIMD4(xy.x, xy.y, 1, 1)
        let start = SIMD3(a.x, a.y, a.z) / a.w, end = SIMD3(b.x, b.y, b.z) / b.w, d = end - start
        return abs(d.z) < 1e-8 ? start : start - d * (start.z / d.z)
    }
    func localTransform(_ l: SceneLayer) -> simd_float4x4 {
        let props = l.currentProps()
        // Wallpaper Engine scene.json stores Euler angles in radians (e.g. -3.142 for -180°).
        let a = SIMD3<Float>(props.angles)
        var p = SIMD3<Float>(props.origin)
        if parallaxOn {
            let depth = SIMD2<Float>(props.parallaxDepth)
            let objectSpace = SIMD2(p.x - camPos.x, p.y - camPos.y) + mouseVec
            p.x += objectSpace.x * depth.x * parallaxAmount
            p.y += objectSpace.y * depth.y * parallaxAmount
        }
        let s = SIMD3<Float>(props.scale)
        if a == .zero {
            var m = scaling(s)
            m.columns.3 = SIMD4(p, 1)
            return m
        }
        let rotation =
            simd_quatf(angle: a.z, axis: [0, 0, 1]) * simd_quatf(angle: a.y, axis: [0, 1, 0])
            * simd_quatf(angle: a.x, axis: [1, 0, 0])
        return translation(p) * simd_float4x4(rotation) * scaling(s)
    }
}
