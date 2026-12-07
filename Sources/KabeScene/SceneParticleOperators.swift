import Foundation
import simd

/// Compile JSON only when a binding changes, never in the particles x operators inner loop.
struct SceneParticleOperators {
    typealias Centers = [Int: SIMD3<Float>]
    private typealias Step = (inout Particle, Float, Float, Centers) -> Void
    private var steps: [Step] = []
    private var bounds: [(SIMD3<Float>, SIMD3<Float>, Float)] = []

    init(_ definitions: [SceneFields] = []) {
        for op in definitions {
            let start = op.get("starttime", Float.zero), end = op.get("endtime", Float(1))
            func fraction(_ t: Float) -> Float { min(1, max(0, (t - start) / max(0.0001, end - start))) }
            let frequency = op.get("frequency", op.get("frequencymax", Float(1))) * 2 * .pi
            let scale = op.get("amplitude", op.get("scalemax", Float(1)))
            switch op.get("name", "") {
            case "movement":
                let gravity = op.get("gravity", SIMD3<Float>.zero), drag = max(0, op.get("drag", Float.zero))
                steps.append { p, h, _, _ in p.v = (p.v + gravity * h) * exp(-drag * h) }
            case "alphafade":
                let enter = op.get("fadeintime", op.get("fadeinend", Float.zero))
                let exit = op.get("fadeouttime", 1 - op.get("fadeoutstart", Float.zero))
                steps.append { p, _, t, _ in
                    p.alpha *= (enter > 0 ? min(1, t / enter) : 1) * (exit > 0 ? min(1, (1 - t) / exit) : 1)
                }
            case "sizechange":
                let a = op.get("startvalue", Float(1)), b = op.get("endvalue", Float.zero)
                steps.append { p, _, t, _ in p.size *= a + (b - a) * fraction(t) }
            case "colorchange":
                let a = op["startvalue"].flatMap(SIMD3<Float>.decodeSceneValue), b = op.get("endvalue", SIMD3<Float>.zero)
                steps.append { p, _, t, _ in
                    let from = a ?? p.initialColor
                    p.color = from + (b - from) * fraction(t)
                }
            case "oscillatealpha": steps.append { p, _, _, _ in p.alpha += sin(p.phase + p.age * frequency) * scale }
            case "oscillatesize": steps.append { p, _, _, _ in p.size += sin(p.phase + p.age * frequency) * scale }
            case "oscillateposition":
                let amplitude = op.get("amplitude", op.get("scalemax", SIMD3<Float>.one))
                steps.append { p, _, _, _ in p.oscillation += sin(p.phase + p.age * frequency) * amplitude }
            case "turbulence":
                let scale = op.get("scale", Float(0.02)), strength = op.get("strength", Float(1))
                steps.append { p, h, _, _ in
                    let q = p.p * scale + p.age
                    p.v += SIMD3(sin(q.y + p.phase), cos(q.z + p.phase), sin(q.x)) * strength * h
                }
            case "controlpointattract", "vortex":
                let vortex = op.get("name", "") == "vortex", index = op.get("controlpoint", 0)
                let axis = op.get("axis", SIMD3<Float>(0, 0, 1)), strength = op.get("strength", op.get("speed", Float(1)))
                steps.append { p, h, _, centers in
                    let d = (centers[index] ?? .zero) - p.p, direction = d / max(0.001, simd_length(d))
                    p.v += (vortex ? simd_cross(direction, axis) : direction) * strength * h
                }
            case "angularmovement":
                let drag = max(0, op.get("drag", Float.zero)), torque = op.get("force", Float.zero) * .pi / 180
                steps.append { p, h, _, _ in p.spin = (p.spin + torque * h) * exp(-drag * h) }
            case "collisionbounds":
                let lo = op.get("min", SIMD3<Float>(repeating: -100)), hi = op.get("max", SIMD3<Float>(repeating: 100))
                bounds.append((lo, hi, op.get("bounce", 1)))
            default: break
            }
        }
    }
    func advance(_ p: inout Particle, by h: Float, centers: Centers) {
        p.age += h; p.p -= p.oscillation; p.oscillation = .zero
        p.size = p.initialSize; p.alpha = p.initialAlpha; p.color = p.initialColor
        let t = min(1, p.age / p.lifetime)
        for op in steps { op(&p, h, t, centers) }
        p.p += p.v * h + p.oscillation; p.rotation += p.spin * h
        for (lo, hi, bounce) in bounds {
            for k in 0..<3 where p.p[k] < lo[k] || p.p[k] > hi[k] {
                p.p[k] = min(hi[k], max(lo[k], p.p[k])); p.v[k] *= -bounce
            }
        }
    }
}
