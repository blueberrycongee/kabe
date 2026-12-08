import Foundation
import simd

@inline(__always)
private func wpeFade(_ x: Float) -> Float { x * x * x * (x * (x * 6 - 15) + 10) }

@inline(__always)
private func wpeLatticeHash(_ x: Int32, _ y: Int32, _ z: Int32, _ salt: UInt32) -> Float {
    let hx = UInt32(bitPattern: x) &* UInt32(0x8da6b343)
    let hy = UInt32(bitPattern: y) &* UInt32(0xd8163841)
    let hz = UInt32(bitPattern: z) &* UInt32(0xcb1ab31f)
    var h = hx ^ hy ^ hz ^ salt
    h ^= h >> 13; h &*= 0xc2b2ae35; h ^= h >> 16
    return Float(h >> 8) / Float(1 << 24) * 2 - 1
}

@inline(__always)
private func wpeFadeDerivative(_ x: Float) -> Float { 30 * x * x * (x - 1) * (x - 1) }

/// Smooth trilinear noise derivatives in approximately [-1, 1]. Wallpaper Engine uses Perlin noise;
/// this lattice noise has the same continuity and amplitude characteristics while staying
/// allocation-free in the particle inner loop.
@inline(__always)
private func wpeNoiseGradient(_ p: SIMD3<Float>, salt: UInt32) -> SIMD3<Float> {
    let i0 = SIMD3<Float>(p.x.rounded(.down), p.y.rounded(.down), p.z.rounded(.down))
    let f = p - i0
    let u = wpeFade(f.x), v = wpeFade(f.y), w = wpeFade(f.z)
    let du = wpeFadeDerivative(f.x), dv = wpeFadeDerivative(f.y), dw = wpeFadeDerivative(f.z)
    let x0 = Int32(i0.x), y0 = Int32(i0.y), z0 = Int32(i0.z)
    let h000 = wpeLatticeHash(x0, y0, z0, salt)
    let h100 = wpeLatticeHash(x0 + 1, y0, z0, salt)
    let h010 = wpeLatticeHash(x0, y0 + 1, z0, salt)
    let h110 = wpeLatticeHash(x0 + 1, y0 + 1, z0, salt)
    let h001 = wpeLatticeHash(x0, y0, z0 + 1, salt)
    let h101 = wpeLatticeHash(x0 + 1, y0, z0 + 1, salt)
    let h011 = wpeLatticeHash(x0, y0 + 1, z0 + 1, salt)
    let h111 = wpeLatticeHash(x0 + 1, y0 + 1, z0 + 1, salt)
    let x00 = h000 + (h100 - h000) * u
    let x10 = h010 + (h110 - h010) * u
    let x01 = h001 + (h101 - h001) * u
    let x11 = h011 + (h111 - h011) * u
    let y0v = x00 + (x10 - x00) * v
    let y1v = x01 + (x11 - x01) * v
    let dx00 = (h100 - h000) * du
    let dx10 = (h110 - h010) * du
    let dx01 = (h101 - h001) * du
    let dx11 = (h111 - h011) * du
    let dy0x = dx00 + (dx10 - dx00) * v
    let dy1x = dx01 + (dx11 - dx01) * v
    let dx = dy0x + (dy1x - dy0x) * w
    let dy0 = (x10 - x00) * dv
    let dy1 = (x11 - x01) * dv
    let dy = dy0 + (dy1 - dy0) * w
    let dz = (y1v - y0v) * dw
    return SIMD3(dx, dy, dz)
}

/// Analytical curl of three independent noise potentials, matching the structure
/// used by the Windows-parity implementations for turbulence and turbulent velocity.
@inline(__always)
func wpeCurlNoise(_ p: SIMD3<Float>) -> SIMD3<Float> {
    let x = wpeNoiseGradient(p, salt: 0x243f6a88)
    let y = wpeNoiseGradient(p + SIMD3<Float>(89.2, 33.1, 57.3), salt: 0x85a308d3)
    let z = wpeNoiseGradient(p + SIMD3<Float>(100.3, 120.1, 142.2), salt: 0x452821e6)
    return SIMD3(z.y - y.z, x.z - z.x, y.x - x.y)
}

@inline(__always)
func wpeParticleRandom(_ seed: UInt64, _ salt: UInt64) -> Float {
    var h = seed &+ salt &* 0x9e3779b97f4a7c15
    h ^= h >> 30; h &*= 0xbf58476d1ce4e5b9; h ^= h >> 27; h &*= 0x94d049bb133111eb; h ^= h >> 31
    return Float(h >> 40) / 16777216
}

@inline(__always)
private func wpeLerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

/// Compile JSON only when a binding changes, never in the particles x operators inner loop.
/// Uses concrete value-type enum ops instead of boxed closures for zero-overhead inner-loop dispatch.
struct SceneParticleOperators {
    typealias Centers = [Int: SIMD3<Float>]

    private enum CompiledOp {
        case movement(gravity: SIMD3<Float>, drag: Float, speedLimit: Float)
        case alphaFade(enter: Float, exit: Float)
        case alphaChange(start: Float, invSpan: Float, a: Float, b: Float)
        case sizeChange(start: Float, invSpan: Float, a: Float, b: Float)
        case colorChange(start: Float, invSpan: Float, a: SIMD3<Float>, b: SIMD3<Float>)
        case oscillateAlpha(fMin: Float, fMax: Float, sMin: Float, sMax: Float, pMin: Float, pMax: Float, salt: UInt64)
        case oscillateSize(fMin: Float, fMax: Float, sMin: Float, sMax: Float, pMin: Float, pMax: Float, salt: UInt64)
        case oscillatePosition(fMin: Float, fMax: Float, sMin: Float, sMax: Float, pMin: Float, pMax: Float, mask: SIMD3<Float>, salt: UInt64)
        case turbulence(speedMin: Float, speedMax: Float, noiseScale2: Float, timeScale: Float, mask: SIMD3<Float>, phaseMin: Float, phaseMax: Float, salt: UInt64)
        case controlPointAttract(index: Int, scale: Float, threshold: Float, origin: SIMD3<Float>, reduceNearCenter: Bool)
        case vortex(index: Int, axis: SIMD3<Float>, inner: Float, invSpan: Float, speedInner: Float, speedOuter: Float)
        case angularMovement(drag: Float, force: SIMD3<Float>)
        case capVelocity(maxSpeed: Float)
    }

    private var ops: [CompiledOp] = []
    private var bounds: [(SIMD3<Float>, SIMD3<Float>, Float)] = []

    init(_ definitions: [SceneFields] = []) {
        ops.reserveCapacity(definitions.count)
        for (operatorIndex, op) in definitions.enumerated() {
            let start = op.get("starttime", Float.zero), end = op.get("endtime", Float(1))
            let invSpan = 1 / max(0.0001, end - start)
            let salt = UInt64(operatorIndex &+ 1) &* 0x100000001b3
            switch op.get("name", "") {
            case "movement":
                let gravity = op.get("gravity", SIMD3<Float>.zero), drag = op.get("drag", Float.zero)
                let speedLimit = op.get("gravityspeedlimit", op.get("gravityspeedlimitmin", Float.zero))
                ops.append(.movement(gravity: gravity, drag: drag, speedLimit: speedLimit))
            case "alphafade":
                let enter = op.get("fadeintime", op.get("fadeinend", Float(0.5)))
                let exit = op.get("fadeouttime", 1 - op.get("fadeoutstart", Float(0.5)))
                ops.append(.alphaFade(enter: enter, exit: exit))
            case "alphachange":
                let a = op.get("startvalue", Float(1)), b = op.get("endvalue", Float.zero)
                ops.append(.alphaChange(start: start, invSpan: invSpan, a: a, b: b))
            case "sizechange":
                let a = op.get("startvalue", Float(1)), b = op.get("endvalue", Float.zero)
                ops.append(.sizeChange(start: start, invSpan: invSpan, a: a, b: b))
            case "colorchange":
                var a = op["startvalue"].flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>.one
                var b = op["endvalue"].flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>.one
                if simd_max(a.x, simd_max(a.y, a.z)) > 1 { a /= 255 }
                if simd_max(b.x, simd_max(b.y, b.z)) > 1 { b /= 255 }
                ops.append(.colorChange(start: start, invSpan: invSpan, a: a, b: b))
            case "oscillatealpha":
                let fMin = op.get("frequencymin", Float.zero), fMax = op.get("frequencymax", op.get("frequency", Float(1)))
                let sMin = op.get("scalemin", Float.zero), sMax = op.get("scalemax", Float(1))
                let pMin = op.get("phasemin", Float.zero), pMax = op.get("phasemax", Float.pi * 2) + Float.pi * 2
                ops.append(.oscillateAlpha(fMin: fMin, fMax: fMax, sMin: sMin, sMax: sMax, pMin: pMin, pMax: pMax, salt: salt))
            case "oscillatesize":
                let fMin = op.get("frequencymin", Float.zero), fMax = op.get("frequencymax", op.get("frequency", Float(1)))
                let sMin = op.get("scalemin", Float(0.8)), sMax = op.get("scalemax", Float(1.2))
                let pMin = op.get("phasemin", Float.zero), pMax = op.get("phasemax", Float.pi * 2) + Float.pi * 2
                ops.append(.oscillateSize(fMin: fMin, fMax: fMax, sMin: sMin, sMax: sMax, pMin: pMin, pMax: pMax, salt: salt))
            case "oscillateposition":
                let fMin = op.get("frequencymin", Float.zero), fMax = op.get("frequencymax", op.get("frequency", Float(5)))
                let sMin = op.get("scalemin", Float.zero), sMax = op.get("scalemax", Float(1))
                let mask = op.get("mask", SIMD3<Float>(1, 1, 0))
                let pMin = op.get("phasemin", Float.zero), pMax = op.get("phasemax", Float.pi * 2) + Float.pi * 2
                ops.append(.oscillatePosition(fMin: fMin, fMax: fMax, sMin: sMin, sMax: sMax, pMin: pMin, pMax: pMax, mask: mask, salt: salt))
            case "turbulence":
                let speedMin = op.get("speedmin", Float(500)), speedMax = op.get("speedmax", Float(1000))
                let noiseScale = op.get("scale", Float(0.01)), timeScale = op.get("timescale", Float(20))
                let mask = op.get("mask", SIMD3<Float>(1, 1, 0))
                let phaseMin = op.get("phasemin", Float.zero), phaseMax = op.get("phasemax", Float.zero)
                ops.append(.turbulence(speedMin: speedMin, speedMax: speedMax, noiseScale2: noiseScale * 2, timeScale: timeScale, mask: mask, phaseMin: phaseMin, phaseMax: phaseMax, salt: salt))
            case "controlpointattract":
                let index = op.get("controlpoint", 0), scale = op.get("scale", op.get("strength", Float(1)))
                let threshold = op.get("threshold", op.get("distance", Float(1e6)))
                let origin = op.get("origin", SIMD3<Float>.zero)
                let reduceNearCenter = op.get("reducevelocitynearcenter", true)
                ops.append(.controlPointAttract(index: index, scale: scale, threshold: threshold, origin: origin, reduceNearCenter: reduceNearCenter))
            case "vortex":
                let index = op.get("controlpoint", 0)
                let axisRaw = op.get("axis", SIMD3<Float>(0, 0, 1))
                let axis = axisRaw / max(0.0001, simd_length(axisRaw))
                let inner = op.get("distanceinner", Float.zero), outer = op.get("distanceouter", Float(100))
                let speedInner = op.get("speedinner", Float.zero), speedOuter = op.get("speedouter", Float.zero)
                ops.append(.vortex(index: index, axis: axis, inner: inner, invSpan: 1 / max(0.0001, outer - inner), speedInner: speedInner, speedOuter: speedOuter))
            case "angularmovement":
                let drag = op.get("drag", Float.zero), force = op.get("force", SIMD3<Float>.zero)
                ops.append(.angularMovement(drag: drag, force: force))
            case "capvelocity":
                let maxSpeed = op.get("maxspeed", op.get("speed", Float(1000)))
                ops.append(.capVelocity(maxSpeed: maxSpeed))
            case "collisionbounds":
                let lo = op.get("min", SIMD3<Float>(repeating: -100)), hi = op.get("max", SIMD3<Float>(repeating: 100))
                bounds.append((lo, hi, op.get("bounce", 1)))
            default: break
            }
        }
    }

    @inline(__always)
    func advance(_ p: inout Particle, by h: Float, time: Float, centers: Centers, speedScale: Float = 1) {
        p.age += h
        p.p -= p.oscillation
        p.oscillation = .zero
        p.size = p.initialSize
        p.alpha = p.initialAlpha
        p.color = p.initialColor
        let t = min(1, p.age / max(0.0001, p.lifetime))
        for op in ops {
            switch op {
            case .movement(let gravity, let drag, let speedLimit):
                p.p += p.v * h
                if speedLimit <= 0 || simd_length_squared(p.v) < speedLimit * speedLimit {
                    p.v += gravity * speedScale * h
                }
                if drag != 0 { p.v *= max(0, 1 - drag * h) }
            case .alphaFade(let enter, let exit):
                let fadeIn = enter > 0 ? min(1, t / enter) : 1
                let fadeOut = exit < 1 ? min(1, max(0, (1 - t) / max(0.0001, 1 - exit))) : 1
                p.alpha *= min(fadeIn, fadeOut)
            case .alphaChange(let start, let invSpan, let a, let b):
                p.alpha *= wpeLerp(a, b, min(1, max(0, (t - start) * invSpan)))
            case .sizeChange(let start, let invSpan, let a, let b):
                p.size *= wpeLerp(a, b, min(1, max(0, (t - start) * invSpan)))
            case .colorChange(let start, let invSpan, let a, let b):
                p.color *= a + (b - a) * min(1, max(0, (t - start) * invSpan))
            case .oscillateAlpha(let fMin, let fMax, let sMin, let sMax, let pMin, let pMax, let salt):
                let frequency = wpeLerp(fMin, fMax, wpeParticleRandom(p.seed, salt ^ 0x11))
                let phase = wpeLerp(pMin, pMax, wpeParticleRandom(p.seed, salt ^ 0x12))
                let wave = (cos(frequency * p.age + phase) + 1) * 0.5
                p.alpha *= wpeLerp(sMin, sMax, wave)
            case .oscillateSize(let fMin, let fMax, let sMin, let sMax, let pMin, let pMax, let salt):
                let frequency = wpeLerp(fMin, fMax, wpeParticleRandom(p.seed, salt ^ 0x21))
                let phase = wpeLerp(pMin, pMax, wpeParticleRandom(p.seed, salt ^ 0x22))
                let wave = (cos(frequency * p.age + phase) + 1) * 0.5
                p.size *= wpeLerp(sMin, sMax, wave)
            case .oscillatePosition(let fMin, let fMax, let sMin, let sMax, let pMin, let pMax, let mask, let salt):
                let frequency = wpeLerp(fMin, fMax, wpeParticleRandom(p.seed, salt ^ 0x31))
                let amplitude = wpeLerp(sMin, sMax, wpeParticleRandom(p.seed, salt ^ 0x32))
                let phase = wpeLerp(pMin, pMax, wpeParticleRandom(p.seed, salt ^ 0x33))
                p.oscillation += mask * (amplitude * (cos(frequency * p.age + phase) - cos(phase)))
            case .turbulence(let speedMin, let speedMax, let noiseScale2, let timeScale, let mask, let phaseMin, let phaseMax, let salt):
                let phase = wpeLerp(phaseMin, phaseMax, wpeParticleRandom(p.seed, salt ^ 0x41))
                let speed = wpeLerp(speedMin, speedMax, wpeParticleRandom(p.seed, salt ^ 0x42))
                var sample = p.p
                sample.x += phase + time * timeScale
                sample *= noiseScale2
                var curl = wpeCurlNoise(sample)
                curl /= max(0.0001, simd_length(curl))
                p.v += curl * mask * speed * speedScale * h
            case .controlPointAttract(let index, let scale, let threshold, let origin, let reduceNearCenter):
                let target = (centers[index] ?? .zero) + origin
                let d = target - p.p, distSq = simd_length_squared(d)
                guard distSq > 1e-8, distSq <= threshold * threshold else { continue }
                let distance = sqrt(distSq)
                var force = scale
                if reduceNearCenter { force *= min(1, distance / max(0.0001, threshold)) }
                p.v += d / distance * force * speedScale * h
            case .vortex(let index, let axis, let inner, let invSpan, let speedInner, let speedOuter):
                let center = centers[index] ?? .zero
                let d = p.p - center, along = simd_dot(d, axis)
                let radialVector = d - axis * along, radius = simd_length(radialVector)
                guard radius > 0.0001 else { continue }
                let blend = min(1, max(0, (radius - inner) * invSpan))
                let speed = wpeLerp(speedInner, speedOuter, blend)
                let tangent = simd_cross(axis, radialVector / radius)
                p.v += tangent * speed * speedScale * h
            case .angularMovement(let drag, let force):
                p.rotation += p.spin * h
                p.spin += force * h
                if drag != 0 { p.spin *= max(0, 1 - drag * h) }
            case .capVelocity(let maxSpeed):
                let speedSq = simd_length_squared(p.v)
                if speedSq > maxSpeed * maxSpeed { p.v *= maxSpeed / max(0.0001, sqrt(speedSq)) }
            }
        }
        p.p += p.oscillation
        if !bounds.isEmpty {
            for (lo, hi, bounce) in bounds {
                for k in 0..<3 where p.p[k] < lo[k] || p.p[k] > hi[k] {
                    p.p[k] = min(hi[k], max(lo[k], p.p[k]))
                    p.v[k] *= -bounce
                }
            }
        }
    }
}
