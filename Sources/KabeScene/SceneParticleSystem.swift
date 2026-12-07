import Foundation
import KabeAssets
import KabeShader
import simd

struct Particle {
    var p = SIMD3<Float>.zero, v = SIMD3<Float>.zero, oscillation = SIMD3<Float>.zero
    var color = SIMD3<Float>.one, initialColor = SIMD3<Float>.one
    var age: Float = 0, lifetime: Float = 1, size: Float = 8, initialSize: Float = 8
    var alpha: Float = 1, initialAlpha: Float = 1, rotation: Float = 0, spin: Float = 0, phase: Float = 0
}

/// Seeded per layer, with a separate fractional emission clock for every emitter.
struct SceneParticleSystem {
    let definition: SceneBag
    private var particles: [Particle] = [], credits: [Float] = []
    private var seed: UInt64
    private var elapsed: Float = 0, started = false
    private var previousEmitter: simd_float4x4?
    private var operators = SceneParticleOperators(), revision: UInt64?
    var count: Int { particles.count }
    init(definition: SceneBag, seed: UInt64) { self.definition = definition; self.seed = seed }

    private mutating func unit() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(seed >> 40) / 16777216
    }
    private mutating func vector(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>) -> SIMD3<Float> {
        lo + (hi - lo) * SIMD3(unit(), unit(), unit())
    }
    private mutating func spawn(_ e: SceneFields, _ initializers: [SceneFields], _ center: SIMD3<Float>) -> Particle {
        var p = Particle()
        p.phase = unit() * 2 * .pi
        let origin = center + e.get("origin", SIMD3<Float>.zero)
        if e.get("name", "") == "boxrandom" {
            p.p = origin + vector(e.get("distancemin", .zero), e.get("distancemax", .zero))
        } else {
            let theta = unit() * 2 * .pi, z = unit() * 2 - 1, xy = sqrt(max(0, 1 - z * z))
            let axis = SIMD3(xy * cos(theta), xy * sin(theta), z) * e.get("directions", SIMD3<Float>.one)
            let low = e.get("distancemin", SIMD3<Float>.zero), high = e.get("distancemax", SIMD3<Float>.zero)
            p.p = origin + axis * (low + (high - low) * unit())
        }
        for i in initializers {
            func lo(_ d: Float) -> Float { i.get("min", d) }
            func hi(_ d: Float) -> Float { i.get("max", lo(d)) }
            let r = unit()
            func sample(_ d: Float) -> Float { lo(d) + (hi(d) - lo(d)) * r }
            switch i.get("name", "") {
            case "lifetimerandom": p.lifetime = max(0.001, sample(1))
            case "sizerandom": p.size = sample(8)
            case "alpharandom": p.alpha = sample(1)
            case "rotationrandom": p.rotation = sample(0) * .pi / 180
            case "angularvelocityrandom": p.spin = sample(0) * .pi / 180
            case "velocityrandom": p.v += vector(i.get("min", .zero), i.get("max", .zero))
            case "turbulentvelocityrandom":
                let q = p.p * i.get("scale", Float(0.02)) + p.phase
                let noise = SIMD3(sin(q.y) + cos(q.z), sin(q.z) + cos(q.x), sin(q.x) + cos(q.y))
                let low = i.get("speedmin", lo(0)), high = i.get("speedmax", hi(1))
                p.v += noise / max(0.001, simd_length(noise)) * (low + (high - low) * r)
            case "colorrandom":
                let lo = i.get("min", SIMD3<Float>.one)
                p.color = vector(lo, i.get("max", lo))
                if p.color.max() > 1 { p.color /= 255 }
            default: break
            }
        }
        p.initialSize = p.size; p.initialAlpha = p.alpha; p.initialColor = p.color
        return p
    }
    mutating func advance(_ delta: Float, cursor: SIMD3<Float>, emitter: simd_float4x4) {
        let f = definition.fields
        if let previousEmitter, f["flags"]?.fields.get("worldspace", false) == true, previousEmitter != emitter {
            let relative = emitter.inverse * previousEmitter
            for i in particles.indices {
                let p = relative * SIMD4(particles[i].p, 1), v = relative * SIMD4(particles[i].v, 0)
                particles[i].p = [p.x, p.y, p.z]; particles[i].v = [v.x, v.y, v.z]
            }
        }
        previousEmitter = emitter
        let old = elapsed, start = f.get("starttime", Float.zero)
        elapsed += delta
        guard elapsed >= start else { return }
        let emitters = f.entries("emitter"), initializers = f.entries("initializer")
        if revision != definition.revision {
            operators = SceneParticleOperators(f.entries("operator")); revision = definition.revision
        }
        let points = f.entries("controlpoint")
        var centers: SceneParticleOperators.Centers = [:]
        for (i, cp) in points.enumerated() {
            centers[cp.get("id", i)] =
                cp.get("offset", cp.get("origin", SIMD3<Float>.zero)) + (cp.get("locktocursor", false) ? cursor : .zero)
        }
        if credits.count != emitters.count { credits = Array(repeating: 0, count: emitters.count) }
        let limit = min(100_000, max(0, f.get("maxcount", 1000)))
        let dt = max(0, elapsed - max(start, old))
        let steps = max(1, Int(min(120, ceil(dt * 60)))), h = dt / Float(steps)
        for _ in 0..<steps {
            particles.removeAll { $0.age >= $0.lifetime }
            for (i, e) in emitters.enumerated() {
                let burst = e.get("instantaneous", 0)
                credits[i] += max(0, e.get("rate", Float(10))) * h + Float(started ? 0 : max(0, burst))
                if !credits[i].isFinite { credits[i] = Float(limit) }
                let n = Int(min(Float(limit), credits[i].rounded(.down)))
                credits[i] -= credits[i].rounded(.down)
                let center = centers[e.get("controlpoint", 0)] ?? .zero
                for _ in 0..<max(0, min(n, limit - particles.count)) {
                    let particle = spawn(e, initializers, center)
                    particles.append(particle)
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
        var output: [Batch] = []
        var renderers = definition.fields.entries("renderer")
        if renderers.isEmpty { renderers = [[:]] }
        for renderer in renderers {
            let mode = renderer.get("name", "sprite")
            var previous: (SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)?
            for (index, p) in particles.enumerated() {
                let c = SIMD4(p.color, max(0, min(1, p.alpha)))
                let frame = sequence.sprite?.sampleFrame(at: Double(p.age * renderer.get("animationrate", Float(1))))
                let image = frame?.imageId ?? 0, transform = frame?.uvTransform ?? sequence.images[0].uv
                func quad(_ corners: [SIMD3<Float>], _ colors: [SIMD4<Float>]) {
                    if output.last?.image != image { output.append(.init(image: image, vertices: [])) }
                    let uv: [SIMD2<Float>] = [[0, 1], [1, 1], [1, 0], [0, 0]]
                    for i in [0, 1, 2, 0, 2, 3] {
                        let t = transform * SIMD3(uv[i], 1)
                        output[output.count - 1].vertices.append(
                            .init(position: corners[i], texCoord: [t.x, t.y], color: colors[i]))
                    }
                }
                if mode == "rope" {
                    let tangent = particles[min(index + 1, particles.count - 1)].p - particles[max(0, index - 1)].p
                    let n = right * -simd_dot(tangent, up) + up * simd_dot(tangent, right)
                    let edge = n / max(0.001, simd_length(n)) * p.size * 0.5
                    if let (l, r, col) = previous { quad([l, r, p.p + edge, p.p - edge], [col, col, c, c]) }
                    previous = (p.p - edge, p.p + edge, c)
                } else {
                    var x = (right * cos(p.rotation) + up * sin(p.rotation)) * p.size * 0.5
                    var y = (-right * sin(p.rotation) + up * cos(p.rotation)) * p.size * 0.5
                    var center = p.p
                    if mode == "spritetrail", simd_length(p.v) > 0.001 {
                        let a = simd_dot(p.v, right), b = simd_dot(p.v, up), n = max(0.001, hypot(a, b))
                        x = (right * b - up * a) / n * p.size * 0.5
                        let trail = (right * a + up * b) * renderer.get("length", Float(0.1)) * 0.5
                        y = (right * a + up * b) / n * p.size * 0.5 + trail
                        center -= trail
                    }
                    quad([center - x - y, center + x - y, center + x + y, center - x + y], [c, c, c, c])
                }
            }
        }
        return output
    }
}
