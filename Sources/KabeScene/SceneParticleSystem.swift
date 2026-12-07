import Foundation
import KabeAssets
import KabeCore
import KabeShader
import simd

struct Particle {
    var p = SIMD3<Float>.zero, v = SIMD3<Float>.zero, oscillation = SIMD3<Float>.zero
    var color = SIMD3<Float>.one, initialColor = SIMD3<Float>.one
    var age: Float = 0, lifetime: Float = 1, size: Float = 8, initialSize: Float = 8
    var alpha: Float = 1, initialAlpha: Float = 1, rotation: Float = 0, spin: Float = 0, phase: Float = 0
}

/// Seeded per layer, with a separate fractional emission clock for every emitter.
/// All JSON emitter/initializer/control-point definitions are pre-compiled on revision change
/// to avoid per-particle string splitting in hot render loops.
struct SceneParticleSystem {
    private struct CompiledEmitter {
        let isBox: Bool
        let origin: SIMD3<Float>
        let distanceMin: SIMD3<Float>
        let distanceMax: SIMD3<Float>
        let directions: SIMD3<Float>
        let rate: Float
        let instantaneous: Int
        let controlPoint: Int
        let audioMode: Int
        let audioFreqStart: Int
        let audioFreqEnd: Int
        let audioBounds: SIMD2<Float>
    }

    private enum CompiledInitializer {
        case lifetime(Float, Float)
        case size(Float, Float)
        case alpha(Float, Float)
        case rotation(Float, Float)
        case angularVelocity(Float, Float)
        case velocity(SIMD3<Float>, SIMD3<Float>)
        case turbulentVelocity(scale: Float, speedMin: Float, speedMax: Float)
        case color(SIMD3<Float>, SIMD3<Float>)
    }

    private struct CompiledControlPoint {
        let id: Int
        let offset: SIMD3<Float>
        let lockToCursor: Bool
    }

    private struct CompiledRenderer {
        let mode: String
        let animationRate: Float
        let length: Float
    }

    let definition: SceneBag
    private var particles: [Particle] = [], credits: [Float] = []
    private var seed: UInt64
    private var elapsed: Float = 0, started = false, prewarmed = false
    private var previousEmitter: simd_float4x4?
    private var operators = SceneParticleOperators(), revision: UInt64?
    private var compiledEmitters: [CompiledEmitter] = []
    private var compiledInitializers: [CompiledInitializer] = []
    private var compiledControlPoints: [CompiledControlPoint] = []
    private var compiledRenderers: [CompiledRenderer] = [.init(mode: "sprite", animationRate: 1, length: 0.1)]
    private var worldSpace = false
    private var startTime: Float = 0
    private var maxCount = 1000
    var count: Int { particles.count }
    init(definition: SceneBag, seed: UInt64) { self.definition = definition; self.seed = seed }

    private mutating func compileIfNeeded() {
        let rev = definition.revision
        guard revision != rev else { return }
        revision = rev
        let f = definition.fields
        operators = SceneParticleOperators(f.entries("operator"))
        startTime = max(0, f.get("starttime", Float.zero))
        maxCount = min(100_000, max(0, f.get("maxcount", 1000)))
        if let rawFlags = f["flags"] {
            if let bitmask = Int.decodeSceneValue(rawFlags) {
                worldSpace = (bitmask & 1) != 0
            } else {
                worldSpace = rawFlags.fields.get("worldspace", false)
            }
        } else {
            worldSpace = false
        }

        compiledEmitters = f.entries("emitter").map { e in
            let isBox = e.get("name", "") == "boxrandom"
            let dMin = e.get("distancemin", SIMD3<Float>.zero)
            let defaultMax = isBox ? SIMD3<Float>(256, 256, 0) : SIMD3<Float>.zero
            let dMax = e["distancemax"].flatMap(SIMD3<Float>.decodeSceneValue) ?? defaultMax
            let bounds = e.get("audioprocessingbounds", SIMD2<Float>(0.5, 1.0))
            return CompiledEmitter(
                isBox: isBox,
                origin: e.get("origin", SIMD3<Float>.zero),
                distanceMin: dMin,
                distanceMax: dMax,
                directions: e.get("directions", SIMD3<Float>.one),
                rate: max(0, e.get("rate", Float(10))),
                instantaneous: max(0, e.get("instantaneous", 0)),
                controlPoint: e.get("controlpoint", 0),
                audioMode: e.get("audioprocessingmode", 0),
                audioFreqStart: max(0, min(15, e.get("audioprocessingfrequencystart", 0))),
                audioFreqEnd: max(0, min(15, e.get("audioprocessingfrequencyend", 1))),
                audioBounds: bounds)
        }

        compiledInitializers = f.entries("initializer").compactMap { i in
            func lo(_ d: Float) -> Float { i.get("min", d) }
            func hi(_ d: Float) -> Float { i.get("max", lo(d)) }
            switch i.get("name", "") {
            case "lifetimerandom": return .lifetime(lo(1), hi(1))
            case "sizerandom": return .size(lo(8), hi(8))
            case "alpharandom": return .alpha(lo(1), hi(1))
            case "rotationrandom": return .rotation(lo(0) * .pi / 180, hi(0) * .pi / 180)
            case "angularvelocityrandom": return .angularVelocity(lo(0) * .pi / 180, hi(0) * .pi / 180)
            case "velocityrandom": return .velocity(i.get("min", .zero), i.get("max", .zero))
            case "turbulentvelocityrandom":
                return .turbulentVelocity(
                    scale: i.get("scale", Float(0.02)),
                    speedMin: i.get("speedmin", lo(0)),
                    speedMax: i.get("speedmax", hi(1)))
            case "colorrandom":
                let cLo = i.get("min", SIMD3<Float>.one)
                return .color(cLo, i.get("max", cLo))
            default: return nil
            }
        }

        compiledControlPoints = f.entries("controlpoint").enumerated().map { (idx, cp) in
            CompiledControlPoint(
                id: cp.get("id", idx),
                offset: cp.get("offset", cp.get("origin", SIMD3<Float>.zero)),
                lockToCursor: cp.get("locktocursor", false))
        }

        let rawRenderers = f.entries("renderer")
        if rawRenderers.isEmpty {
            compiledRenderers = [.init(mode: "sprite", animationRate: 1, length: 0.1)]
        } else {
            compiledRenderers = rawRenderers.map { r in
                CompiledRenderer(
                    mode: r.get("name", "sprite"),
                    animationRate: r.get("animationrate", Float(1)),
                    length: r.get("length", Float(0.1)))
            }
        }
    }

    private func audioEmissionFactor(for emitter: CompiledEmitter, audio: AudioSpectrumSnapshot) -> Float {
        guard emitter.audioMode > 0 else { return 1 }
        let start = min(emitter.audioFreqStart, emitter.audioFreqEnd)
        let end = max(emitter.audioFreqStart, emitter.audioFreqEnd)
        var sum: Float = 0
        var count: Float = 0
        for bin in start...end {
            switch emitter.audioMode {
            case 1:
                if bin < audio.left16.count { sum += audio.left16[bin]; count += 1 }
            case 2:
                if bin < audio.right16.count { sum += audio.right16[bin]; count += 1 }
            default:
                if bin < audio.left16.count { sum += audio.left16[bin]; count += 1 }
                if bin < audio.right16.count { sum += audio.right16[bin]; count += 1 }
            }
        }
        let level = count > 0 ? (sum / count) : 0
        let lo = emitter.audioBounds.x
        let hi = max(lo + 1e-4, emitter.audioBounds.y)
        if level <= lo { return 0 }
        let t = min(1, max(0, (level - lo) / (hi - lo)))
        return t * t * (3 - 2 * t)
    }

    @inline(__always)
    private mutating func unit() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(seed >> 40) / 16777216
    }

    @inline(__always)
    private mutating func vector(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>) -> SIMD3<Float> {
        lo + (hi - lo) * SIMD3(unit(), unit(), unit())
    }

    private mutating func spawn(_ e: CompiledEmitter, _ center: SIMD3<Float>) -> Particle {
        var p = Particle()
        p.phase = unit() * 2 * .pi
        let origin = center + e.origin
        if e.isBox {
            if e.distanceMin.x < 0 || e.distanceMin.y < 0 || e.distanceMin.z < 0 {
                p.p = origin + vector(e.distanceMin, e.distanceMax)
            } else {
                // Wallpaper Engine boxrandom uses distancemax as symmetric half-extents around origin.
                let half = simd_max(e.distanceMin, e.distanceMax)
                p.p = origin + vector(-half, half) * e.directions
            }
        } else {
            let theta = unit() * 2 * .pi, z = unit() * 2 - 1, xy = sqrt(max(0, 1 - z * z))
            let axis = SIMD3(xy * cos(theta), xy * sin(theta), z) * e.directions
            p.p = origin + axis * (e.distanceMin + (e.distanceMax - e.distanceMin) * unit())
        }
        for initSpec in compiledInitializers {
            let r = unit()
            switch initSpec {
            case .lifetime(let lo, let hi): p.lifetime = max(0.001, lo + (hi - lo) * r)
            case .size(let lo, let hi): p.size = lo + (hi - lo) * r
            case .alpha(let lo, let hi): p.alpha = lo + (hi - lo) * r
            case .rotation(let lo, let hi): p.rotation = lo + (hi - lo) * r
            case .angularVelocity(let lo, let hi): p.spin = lo + (hi - lo) * r
            case .velocity(let lo, let hi): p.v += vector(lo, hi)
            case .turbulentVelocity(let scale, let speedMin, let speedMax):
                let q = p.p * scale + p.phase
                let noise = SIMD3(sin(q.y) + cos(q.z), sin(q.z) + cos(q.x), sin(q.x) + cos(q.y))
                p.v += noise / max(0.001, simd_length(noise)) * (speedMin + (speedMax - speedMin) * r)
            case .color(let lo, let hi):
                p.color = vector(lo, hi)
                if p.color.max() > 1 { p.color /= 255 }
            }
        }
        p.initialSize = p.size; p.initialAlpha = p.alpha; p.initialColor = p.color
        return p
    }

    mutating func advance(
        _ delta: Float, cursor: SIMD3<Float>, emitter: simd_float4x4, audio: AudioSpectrumSnapshot = .silent
    ) {
        compileIfNeeded()
        if let previousEmitter, worldSpace, previousEmitter != emitter {
            let relative = emitter.inverse * previousEmitter
            for i in particles.indices {
                let p = relative * SIMD4(particles[i].p, 1), v = relative * SIMD4(particles[i].v, 0)
                particles[i].p = [p.x, p.y, p.z]; particles[i].v = [v.x, v.y, v.z]
            }
        }
        previousEmitter = emitter

        var centers: SceneParticleOperators.Centers = [:]
        for cp in compiledControlPoints {
            centers[cp.id] = cp.offset + (cp.lockToCursor ? cursor : .zero)
        }
        if credits.count != compiledEmitters.count { credits = Array(repeating: 0, count: compiledEmitters.count) }

        // Pre-simulate `starttime` seconds on first activation (Wallpaper Engine pre-warm semantics)
        // so fireflies, snow, ash, and fog are already present on frame 0.
        var totalDT = max(0, delta)
        if !prewarmed {
            prewarmed = true
            if startTime > 0 {
                totalDT += min(15.0, startTime)
            }
        }
        elapsed += delta
        guard totalDT > 0 || !started else { return }

        let steps = max(1, Int(min(180, ceil(totalDT * 30)))), h = totalDT / Float(steps)
        for _ in 0..<steps {
            particles.removeAll { $0.age >= $0.lifetime }
            for (i, e) in compiledEmitters.enumerated() {
                let audioScale = audioEmissionFactor(for: e, audio: audio)
                let burst = started ? 0 : (audioScale > 0 ? e.instantaneous : 0)
                credits[i] += e.rate * audioScale * h + Float(burst)
                if !credits[i].isFinite { credits[i] = Float(maxCount) }
                let n = Int(min(Float(maxCount), credits[i].rounded(.down)))
                credits[i] -= credits[i].rounded(.down)
                let center = centers[e.controlPoint] ?? .zero
                let spawnCount = max(0, min(n, maxCount - particles.count))
                if spawnCount > 0 {
                    particles.reserveCapacity(particles.count + spawnCount)
                    for _ in 0..<spawnCount {
                        particles.append(spawn(e, center))
                    }
                }
            }
            started = true
            for j in particles.indices {
                operators.advance(&particles[j], by: h, centers: centers)
            }
        }
        particles.removeAll { $0.age >= $0.lifetime }
    }

    /// Camera-facing axes are expressed in emitter-local coordinates.
    struct Batch { let image: Int; var vertices: [KabeShaderVertex] }

    func batches(right: SIMD3<Float>, up: SIMD3<Float>, sequence: AnimatedTexture) -> [Batch] {
        guard !particles.isEmpty else { return [] }
        var output: [Batch] = []
        let sprite = sequence.sprite
        let defaultUV = sequence.images[0].uv
        for renderer in compiledRenderers {
            let mode = renderer.mode
            var previous: (SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)?
            for (index, p) in particles.enumerated() {
                let c = SIMD4(p.color, max(0, min(1, p.alpha)))
                let frame = sprite?.sampleFrame(at: Double(p.age * renderer.animationRate))
                let image = frame?.imageId ?? 0, transform = frame?.uvTransform ?? defaultUV
                func quad(_ c0: SIMD3<Float>, _ c1: SIMD3<Float>, _ c2: SIMD3<Float>, _ c3: SIMD3<Float>,
                          _ col0: SIMD4<Float>, _ col1: SIMD4<Float>, _ col2: SIMD4<Float>, _ col3: SIMD4<Float>) {
                    if output.last?.image != image {
                        var b = Batch(image: image, vertices: [])
                        b.vertices.reserveCapacity(particles.count * 6)
                        output.append(b)
                    }
                    let t0 = transform * SIMD3<Float>(0, 1, 1)
                    let t1 = transform * SIMD3<Float>(1, 1, 1)
                    let t2 = transform * SIMD3<Float>(1, 0, 1)
                    let t3 = transform * SIMD3<Float>(0, 0, 1)
                    let idx = output.count - 1
                    output[idx].vertices.append(.init(position: c0, texCoord: [t0.x, t0.y], color: col0))
                    output[idx].vertices.append(.init(position: c1, texCoord: [t1.x, t1.y], color: col1))
                    output[idx].vertices.append(.init(position: c2, texCoord: [t2.x, t2.y], color: col2))
                    output[idx].vertices.append(.init(position: c0, texCoord: [t0.x, t0.y], color: col0))
                    output[idx].vertices.append(.init(position: c2, texCoord: [t2.x, t2.y], color: col2))
                    output[idx].vertices.append(.init(position: c3, texCoord: [t3.x, t3.y], color: col3))
                }
                if mode == "rope" {
                    let tangent = particles[min(index + 1, particles.count - 1)].p - particles[max(0, index - 1)].p
                    let n = right * -simd_dot(tangent, up) + up * simd_dot(tangent, right)
                    let edge = n / max(0.001, simd_length(n)) * p.size * 0.5
                    if let (l, r, col) = previous { quad(l, r, p.p + edge, p.p - edge, col, col, c, c) }
                    previous = (p.p - edge, p.p + edge, c)
                } else {
                    let cs = cos(p.rotation), sn = sin(p.rotation), half = p.size * 0.5
                    var x = (right * cs + up * sn) * half
                    var y = (-right * sn + up * cs) * half
                    var center = p.p
                    if mode == "spritetrail", simd_length(p.v) > 0.001 {
                        let a = simd_dot(p.v, right), b = simd_dot(p.v, up), n = max(0.001, hypot(a, b))
                        x = (right * b - up * a) / n * half
                        let trail = (right * a + up * b) * renderer.length * 0.5
                        y = (right * a + up * b) / n * half + trail
                        center -= trail
                    }
                    quad(center - x - y, center + x - y, center + x + y, center - x + y, c, c, c, c)
                }
            }
        }
        return output
    }
}
