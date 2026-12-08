import Foundation
import KabeAssets
import KabeCore
import KabeShader
import simd

struct Particle {
    var p = SIMD3<Float>.zero, v = SIMD3<Float>.zero, oscillation = SIMD3<Float>.zero
    var color = SIMD3<Float>.one, initialColor = SIMD3<Float>.one
    var age: Float = 0, lifetime: Float = 1, size: Float = 8, initialSize: Float = 8
    var alpha: Float = 1, initialAlpha: Float = 1
    var rotation = SIMD3<Float>.zero, spin = SIMD3<Float>.zero
    var phase: Float = 0, seed: UInt64 = 0, id: Int = 0
}

enum ParticleEventKind: Sendable { case spawn, death }

struct ParticleEvent: Sendable {
    let kind: ParticleEventKind
    let id: Int
    let position, velocity, color: SIMD3<Float>
    let size, alpha: Float
    let rotation: SIMD3<Float>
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
        let sign: SIMD3<Float>
        let rate: Float
        let instantaneous: Int
        let controlPoint: Int
        let speedMin: Float
        let speedMax: Float
        let delay: Float
        let duration: Float
        let onePerFrame: Bool
        let audioMode: Int
        let audioFreqStart: Int
        let audioFreqEnd: Int
        let audioBounds: SIMD2<Float>
        let audioExponent: Float
    }

    private enum CompiledInitializer {
        case lifetime(Float, Float, Float)
        case size(Float, Float, Float)
        case alpha(Float, Float, Float)
        case rotation(SIMD3<Float>, SIMD3<Float>, Float)
        case angularVelocity(SIMD3<Float>, SIMD3<Float>, Float)
        case velocity(SIMD3<Float>, SIMD3<Float>, Float)
        case turbulentVelocity(scale: Float, timescale: Float, offset: Float, speedMin: Float, speedMax: Float,
                               phaseMin: Float, phaseMax: Float, forward: SIMD3<Float>, right: SIMD3<Float>)
        case color(SIMD3<Float>, SIMD3<Float>, Float)
        case mapAroundControlPoint(controlPoint: Int, count: Int, speedMin: SIMD3<Float>, speedMax: SIMD3<Float>)
        case mapBetweenControlPoints(start: Int, end: Int, count: Int, speedMin: SIMD3<Float>, speedMax: SIMD3<Float>)
    }

    private struct CompiledControlPoint {
        let id: Int
        let offset: SIMD3<Float>
        let lockToCursor: Bool
        let worldSpace: Bool
    }

    private struct CompiledRenderer {
        let mode: String
        let length: Float
        let minLength: Float
        let maxLength: Float
        let subdivision: Int
        let segments: Int
        let uvScale: Float
        let orientationWorldSpace: Bool
    }

    private struct InstanceOverride {
        var alpha: Float = 1, size: Float = 1, lifetime: Float = 1, speed: Float = 1, count: Float = 1, rate: Float = 1
        var color: SIMD3<Float>?
        var colorn: SIMD3<Float>?
        var controlPoints: [Int: SIMD3<Float>] = [:]
    }

    let definition: SceneBag
    private var particles: [Particle] = [], credits: [Float] = []
    private var emitterClocks: [Float] = [], instantaneousDone: [Bool] = []
    private var seed: UInt64, nextParticleID = 1
    private var elapsed: Float = 0, started = false, prewarmed = false
    private var previousEmitter: simd_float4x4?
    private var operators = SceneParticleOperators(), revision: UInt64?, overrideRevision: UInt64?, compiledOverrideRevision: UInt64?
    private var compiledEmitters: [CompiledEmitter] = []
    private var compiledInitializers: [CompiledInitializer] = []
    private var compiledControlPoints: [CompiledControlPoint] = []
    private var compiledRenderers: [CompiledRenderer] = [.init(mode: "sprite", length: 0.05, minLength: 0, maxLength: 10, subdivision: 3, segments: 8, uvScale: 1, orientationWorldSpace: false)]
    private var instanceOverride = InstanceOverride()
    private var rawInstanceOverride: SceneFields?
    private var worldSpace = false, perspective = false, noFrameBlending = false
    private var startTime: Float = 0
    private var maxCount = 1000
    private var animationMode = "sequence", sequenceMultiplier: Float = 1
    private var sequenceCursor: [String: Int] = [:]
    private(set) var events: [ParticleEvent] = []
    private(set) var hasEmitted = false
    /// Local-space anchor used by event child instances. Nil for ordinary/static systems.
    var eventAnchor: SIMD3<Float>?
    var emissionEnabled = true
    var count: Int { particles.count }
    var liveParticles: [Particle] { particles }

    init(definition: SceneBag, seed: UInt64) { self.definition = definition; self.seed = seed }

    mutating func setInstanceOverride(_ fields: SceneFields?, revision rev: UInt64) {
        if fields == rawInstanceOverride, overrideRevision != nil { return }
        rawInstanceOverride = fields
        var parsed = InstanceOverride()
        guard let fields else {
            instanceOverride = parsed
            overrideRevision = rev
            return
        }
        parsed.alpha = fields.get("alpha", Float(1))
        parsed.size = fields.get("size", Float(1))
        parsed.lifetime = fields.get("lifetime", Float(1))
        parsed.speed = fields.get("speed", Float(1))
        parsed.count = fields.get("count", Float(1))
        parsed.rate = fields.get("rate", Float(1))
        if var color = fields["color"].flatMap(SIMD3<Float>.decodeSceneValue) {
            if simd_max(color.x, simd_max(color.y, color.z)) > 1 { color /= 255 }
            parsed.color = color
        }
        if var colorn = fields["colorn"].flatMap(SIMD3<Float>.decodeSceneValue) {
            if simd_max(colorn.x, simd_max(colorn.y, colorn.z)) > 1 { colorn /= 255 }
            parsed.colorn = colorn
        }
        for index in 0..<8 {
            if let position = fields["controlpoint\(index)"].flatMap(SIMD3<Float>.decodeSceneValue) {
                parsed.controlPoints[index] = position
            }
        }
        instanceOverride = parsed
        overrideRevision = rev
    }

    private mutating func compileIfNeeded() {
        let rev = definition.revision
        guard revision != rev || compiledOverrideRevision != overrideRevision else { return }
        revision = rev
        compiledOverrideRevision = overrideRevision
        let f = definition.fields
        operators = SceneParticleOperators(f.entries("operator"))
        startTime = max(0, f.get("starttime", Float.zero))
        maxCount = min(100_000, max(0, f.get("maxcount", 1000)))
        animationMode = f.get("animationmode", "sequence")
        sequenceMultiplier = max(0, f.get("sequencemultiplier", Float(1)))
        if let rawFlags = f["flags"] {
            if let bitmask = Int.decodeSceneValue(rawFlags) {
                worldSpace = (bitmask & 1) != 0
                noFrameBlending = (bitmask & 2) != 0
                perspective = (bitmask & 4) != 0
            } else {
                worldSpace = rawFlags.fields.get("worldspace", false)
                noFrameBlending = rawFlags.fields.get("spritenoframeblending", false)
                perspective = rawFlags.fields.get("perspective", false)
            }
        } else {
            worldSpace = false; noFrameBlending = false; perspective = false
        }

        compiledEmitters = f.entries("emitter").map { e in
            let isBox = e.get("name", "") == "boxrandom"
            let dMin = e.get("distancemin", SIMD3<Float>.zero)
            let defaultMax = isBox ? SIMD3<Float>(256, 256, 0) : SIMD3<Float>(repeating: 256)
            let dMax = e["distancemax"].flatMap(SIMD3<Float>.decodeSceneValue) ?? defaultMax
            let bounds = e.get("audioprocessingbounds", SIMD2<Float>(0, 1))
            let flags = e.get("flags", 0)
            return CompiledEmitter(
                isBox: isBox,
                origin: e.get("origin", SIMD3<Float>.zero),
                distanceMin: dMin,
                distanceMax: dMax,
                directions: e.get("directions", SIMD3<Float>.one),
                sign: e.get("sign", SIMD3<Float>.zero),
                rate: max(0, e.get("rate", Float(5))),
                instantaneous: max(0, e.get("instantaneous", 0)),
                controlPoint: max(0, e.get("controlpoint", 0)),
                speedMin: e.get("speedmin", Float.zero),
                speedMax: e.get("speedmax", Float.zero),
                delay: max(0, e.get("delay", Float.zero)),
                duration: max(0, e.get("duration", Float.zero)),
                onePerFrame: (flags & 2) != 0,
                audioMode: e.get("audioprocessingmode", 0),
                audioFreqStart: max(0, min(15, e.get("audioprocessingfrequencystart", 0))),
                audioFreqEnd: max(0, min(15, e.get("audioprocessingfrequencyend", 1))),
                audioBounds: bounds,
                audioExponent: e.get("audioprocessingexponent", Float(1)))
        }

        compiledInitializers = f.entries("initializer").compactMap { i in
            func lo(_ d: Float) -> Float { i.get("min", d) }
            func hi(_ d: Float) -> Float { i.get("max", lo(d)) }
            let exponent = i.get("exponent", Float(1))
            switch i.get("name", "") {
            case "lifetimerandom": return .lifetime(lo(1), hi(1), exponent)
            case "sizerandom": return .size(lo(8), hi(8), exponent)
            case "alpharandom": return .alpha(lo(1), hi(1), exponent)
            case "rotationrandom":
                // Serialized particle rotations are radians. The editor displays degrees, but real
                // workshop JSON uses values such as 6.283 for one full turn.
                let loV = i["min"].flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>(repeating: lo(0))
                let hiV = i["max"].flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>(repeating: hi(0))
                return .rotation(loV, hiV, exponent)
            case "angularvelocityrandom":
                let loV = i["min"].flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>(repeating: lo(0))
                let hiV = i["max"].flatMap(SIMD3<Float>.decodeSceneValue) ?? SIMD3<Float>(repeating: hi(0))
                return .angularVelocity(loV, hiV, exponent)
            case "velocityrandom": return .velocity(i.get("min", .zero), i.get("max", .zero), exponent)
            case "turbulentvelocityrandom":
                return .turbulentVelocity(
                    scale: i.get("scale", Float(1)),
                    timescale: i.get("timescale", Float(1)),
                    offset: i.get("offset", Float.zero),
                    speedMin: i.get("speedmin", Float(100)),
                    speedMax: i.get("speedmax", Float(250)),
                    phaseMin: i.get("phasemin", Float.zero),
                    phaseMax: i.get("phasemax", Float(0.1)),
                    forward: i.get("forward", SIMD3<Float>(0, 1, 0)),
                    right: i.get("right", SIMD3<Float>(0, 0, 1)))
            case "colorrandom":
                var cLo = i.get("min", SIMD3<Float>(repeating: 0))
                var cHi = i.get("max", cLo)
                if simd_max(cHi.x, simd_max(cHi.y, cHi.z)) > 1 || simd_max(cLo.x, simd_max(cLo.y, cLo.z)) > 1 {
                    cLo /= 255; cHi /= 255
                }
                return .color(cLo, cHi, exponent)
            case "mapsequencearoundcontrolpoint":
                return .mapAroundControlPoint(
                    controlPoint: i.get("controlpoint", 0), count: max(1, i.get("count", 1)),
                    speedMin: i.get("speedmin", .zero), speedMax: i.get("speedmax", .zero))
            case "mapsequencebetweencontrolpoints":
                return .mapBetweenControlPoints(
                    start: i.get("controlpointstart", 0), end: i.get("controlpointend", 1), count: max(1, i.get("count", 1)),
                    speedMin: i.get("speedmin", .zero), speedMax: i.get("speedmax", .zero))
            default: return nil
            }
        }

        compiledControlPoints = f.entries("controlpoint").enumerated().map { (idx, cp) in
            let bitmask = cp.get("flags", 0)
            return CompiledControlPoint(
                id: cp.get("id", idx),
                offset: cp.get("offset", cp.get("origin", SIMD3<Float>.zero)),
                lockToCursor: (bitmask & 1) != 0 || cp.get("locktocursor", false),
                worldSpace: (bitmask & 2) != 0)
        }

        let rawRenderers = f.entries("renderer")
        compiledRenderers = rawRenderers.isEmpty ? [CompiledRenderer(mode: "sprite", length: 0.05, minLength: 0, maxLength: 10, subdivision: 3, segments: 8, uvScale: 1, orientationWorldSpace: false)] : rawRenderers.map { r in
            CompiledRenderer(
                mode: r.get("name", "sprite"),
                length: r.get("length", Float(0.05)),
                minLength: r.get("minlength", Float.zero),
                maxLength: r.get("maxlength", Float(10)),
                subdivision: max(1, r.get("subdivision", 3)),
                segments: max(1, r.get("segments", 8)),
                uvScale: max(0.0001, r.get("uvscale", Float(1))),
                orientationWorldSpace: r.get("worldspace", false))
        }
        credits = Array(repeating: 0, count: compiledEmitters.count)
        emitterClocks = Array(repeating: 0, count: compiledEmitters.count)
        instantaneousDone = Array(repeating: false, count: compiledEmitters.count)
    }

    private func audioEmissionFactor(for emitter: CompiledEmitter, audio: AudioSpectrumSnapshot) -> Float {
        guard emitter.audioMode > 0 else { return 1 }
        let start = min(emitter.audioFreqStart, emitter.audioFreqEnd)
        let end = max(emitter.audioFreqStart, emitter.audioFreqEnd)
        var sum: Float = 0, count: Float = 0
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
        let lo = emitter.audioBounds.x, hi = max(lo + 1e-4, emitter.audioBounds.y)
        guard level > lo else { return 0 }
        let t = min(1, max(0, (level - lo) / (hi - lo)))
        return pow(t, max(0.0001, emitter.audioExponent))
    }

    @inline(__always)
    private mutating func unit() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(seed >> 40) / 16777216
    }

    @inline(__always)
    private mutating func random(_ lo: Float, _ hi: Float, exponent: Float = 1) -> Float {
        lo + (hi - lo) * pow(unit(), max(0.0001, exponent))
    }

    @inline(__always)
    private mutating func vector(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, exponent: Float = 1) -> SIMD3<Float> {
        SIMD3(random(lo.x, hi.x, exponent: exponent), random(lo.y, hi.y, exponent: exponent), random(lo.z, hi.z, exponent: exponent))
    }

    private mutating func spawn(_ e: CompiledEmitter, _ center: SIMD3<Float>, centers: SceneParticleOperators.Centers) -> Particle {
        var particle = Particle()
        particle.id = nextParticleID; nextParticleID += 1
        particle.seed = UInt64(truncatingIfNeeded: particle.id) &+ (seed &<< 1)
        particle.phase = unit() * 2 * .pi
        let origin = center + e.origin
        var radial = SIMD3<Float>(0, 1, 0)
        if e.isBox {
            var offset = SIMD3<Float>.zero
            for axis in 0..<3 {
                let magnitude = random(min(e.distanceMin[axis], e.distanceMax[axis]), max(e.distanceMin[axis], e.distanceMax[axis]))
                let forced = e.sign[axis]
                let s = forced != 0 ? forced : (unit() < 0.5 ? -1 : 1)
                offset[axis] = magnitude * s * e.directions[axis]
            }
            particle.p = origin + offset
            radial = simd_length(offset) > 0.0001 ? offset / simd_length(offset) : radial
        } else {
            let theta = unit() * 2 * .pi
            var axis: SIMD3<Float>
            if perspective {
                let z = unit() * 2 - 1, xy = sqrt(max(0, 1 - z * z))
                axis = SIMD3(xy * cos(theta), xy * sin(theta), z) * e.directions
            } else {
                axis = SIMD3(cos(theta), sin(theta), 0) * e.directions
            }
            for component in 0..<3 where e.sign[component] != 0 { axis[component] = abs(axis[component]) * e.sign[component] }
            // Orthographic systems emit in a disk; perspective systems emit in a volume sphere.
            let shapeRandom = perspective ? pow(unit(), 1.0 / 3.0) : sqrt(unit())
            let radius = e.distanceMin.x + (e.distanceMax.x - e.distanceMin.x) * shapeRandom
            let offset = axis * radius
            particle.p = origin + offset
            radial = simd_length(axis) > 0.0001 ? axis / simd_length(axis) : radial
        }
        let radialSpeed = random(e.speedMin, e.speedMax)
        if radialSpeed != 0 { particle.v += radial * radialSpeed }

        for (initializerIndex, initSpec) in compiledInitializers.enumerated() {
            switch initSpec {
            case .lifetime(let lo, let hi, let exponent): particle.lifetime = max(0.001, random(lo, hi, exponent: exponent))
            case .size(let lo, let hi, let exponent): particle.size = random(lo, hi, exponent: exponent)
            case .alpha(let lo, let hi, let exponent): particle.alpha = random(lo, hi, exponent: exponent)
            case .rotation(let lo, let hi, let exponent): particle.rotation = vector(lo, hi, exponent: exponent)
            case .angularVelocity(let lo, let hi, let exponent): particle.spin = vector(lo, hi, exponent: exponent)
            case .velocity(let lo, let hi, let exponent): particle.v += vector(lo, hi, exponent: exponent)
            case .turbulentVelocity(let scale, let timescale, let offset, let speedMin, let speedMax, let phaseMin, let phaseMax, let forward, let right):
                let phase = random(phaseMin, phaseMax)
                var noisePosition = forward * 0.0001 + SIMD3<Float>(repeating: phase)
                noisePosition.x += elapsed * timescale
                var direction = wpeCurlNoise(noisePosition)
                direction /= max(0.0001, simd_length(direction))
                let f = forward / max(0.0001, simd_length(forward))
                let r = right / max(0.0001, simd_length(right))
                if simd_dot(f, direction) < 0 { direction = -direction }
                direction = f + direction * scale
                if offset != 0 {
                    let q = simd_quatf(angle: -offset, axis: r)
                    direction = q.act(direction)
                }
                direction /= max(0.0001, simd_length(direction))
                particle.v += direction * random(speedMin, speedMax)
            case .color(let lo, let hi, let exponent):
                let r = pow(unit(), max(0.0001, exponent))
                particle.color = lo + (hi - lo) * r
            case .mapAroundControlPoint(let controlPoint, let count, let speedMin, let speedMax):
                let key = "around\(initializerIndex)"
                let index = sequenceCursor[key] ?? 0
                sequenceCursor[key] = (index + 1) % max(1, count)
                let angle = Float(index) / Float(max(1, count)) * 2 * .pi
                let center = centers[controlPoint] ?? center
                let original = particle.p - center
                let radius = max(0.0001, hypot(original.x, original.y))
                particle.p = center + SIMD3(cos(angle) * radius, sin(angle) * radius, original.z)
                let tangent = SIMD3(-sin(angle), cos(angle), 0), outward = SIMD3(cos(angle), sin(angle), 0)
                let speed = vector(speedMin, speedMax)
                particle.v += tangent * speed.x + outward * speed.y + SIMD3(0, 0, speed.z)
            case .mapBetweenControlPoints(let start, let end, let count, let speedMin, let speedMax):
                let key = "between\(initializerIndex)"
                let index = sequenceCursor[key] ?? 0
                sequenceCursor[key] = (index + 1) % max(1, count)
                let t = count <= 1 ? 0 : Float(index) / Float(count - 1)
                let a = centers[start] ?? .zero, b = centers[end] ?? .zero
                particle.p = a + (b - a) * t
                particle.v += vector(speedMin, speedMax)
            }
        }

        particle.lifetime = max(0.001, particle.lifetime * instanceOverride.lifetime)
        particle.size *= instanceOverride.size
        particle.alpha *= instanceOverride.alpha
        particle.v *= instanceOverride.speed
        if let replacement = instanceOverride.color { particle.color = replacement }
        if let multiplier = instanceOverride.colorn { particle.color *= multiplier }
        particle.initialSize = particle.size
        particle.initialAlpha = particle.alpha
        particle.initialColor = particle.color
        return particle
    }

    private func event(for particle: Particle, kind: ParticleEventKind) -> ParticleEvent {
        ParticleEvent(kind: kind, id: particle.id, position: particle.p, velocity: particle.v, color: particle.color,
                      size: particle.size, alpha: particle.alpha, rotation: particle.rotation)
    }

    mutating func advance(
        _ delta: Float, cursor: SIMD3<Float>, emitter: simd_float4x4, audio: AudioSpectrumSnapshot = .silent
    ) {
        compileIfNeeded()
        events.removeAll(keepingCapacity: true)
        if let previousEmitter, worldSpace, previousEmitter != emitter {
            let relative = emitter.inverse * previousEmitter
            for i in particles.indices {
                let p = relative * SIMD4(particles[i].p, 1), v = relative * SIMD4(particles[i].v, 0)
                particles[i].p = [p.x, p.y, p.z]; particles[i].v = [v.x, v.y, v.z]
            }
        }
        previousEmitter = emitter

        var centers: SceneParticleOperators.Centers = [0: .zero]
        for (index, position) in instanceOverride.controlPoints { centers[index] = position }
        for cp in compiledControlPoints {
            var center = cp.offset
            if cp.lockToCursor {
                center = cursor + cp.offset
            } else if cp.worldSpace {
                let local = emitter.inverse * SIMD4(cp.offset, 1)
                center = SIMD3(local.x, local.y, local.z)
            }
            if instanceOverride.controlPoints[cp.id] == nil { centers[cp.id] = center }
        }
        if credits.count != compiledEmitters.count {
            credits = Array(repeating: 0, count: compiledEmitters.count)
            emitterClocks = Array(repeating: 0, count: compiledEmitters.count)
            instantaneousDone = Array(repeating: false, count: compiledEmitters.count)
        }

        // Pre-simulate `starttime` seconds on first activation (Wallpaper Engine pre-warm semantics)
        // so fireflies, snow, ash, and fog are already present on frame 0.
        var totalDT = max(0, delta * max(0, instanceOverride.rate))
        if !prewarmed {
            prewarmed = true
            if startTime > 0 { totalDT += min(15.0, startTime) }
        }
        guard totalDT > 0 || !started else { return }

        let steps = max(1, Int(min(180, ceil(totalDT * 30)))), h = totalDT / Float(steps)
        for _ in 0..<steps {
            for particle in particles where particle.age >= particle.lifetime {
                events.append(event(for: particle, kind: .death))
            }
            particles.removeAll { $0.age >= $0.lifetime }
            for (i, e) in compiledEmitters.enumerated() where emissionEnabled {
                emitterClocks[i] += h
                let localTime = emitterClocks[i] - e.delay
                guard localTime >= 0, e.duration == 0 || localTime <= e.duration else { continue }
                let audioScale = audioEmissionFactor(for: e, audio: audio)
                var addition = e.rate * instanceOverride.count * audioScale * h
                if !instantaneousDone[i] {
                    addition += Float(e.instantaneous)
                    instantaneousDone[i] = true
                }
                credits[i] += addition
                let effectiveMax = min(100_000, max(1, Int((Float(maxCount) * max(1, instanceOverride.count)).rounded())))
                if !credits[i].isFinite { credits[i] = Float(effectiveMax) }
                var n = Int(min(Float(effectiveMax), credits[i].rounded(.down)))
                credits[i] -= credits[i].rounded(.down)
                if e.onePerFrame { n = min(n, 1) }
                let center = centers[e.controlPoint] ?? .zero
                let spawnCount = max(0, min(n, effectiveMax - particles.count))
                if spawnCount > 0 {
                    particles.reserveCapacity(particles.count + spawnCount)
                    for _ in 0..<spawnCount {
                        let particle = spawn(e, center, centers: centers)
                        particles.append(particle)
                        hasEmitted = true
                        events.append(event(for: particle, kind: .spawn))
                    }
                }
            }
            started = true
            for j in particles.indices {
                operators.advance(&particles[j], by: h, time: elapsed, centers: centers, speedScale: instanceOverride.speed)
            }
            elapsed += h
        }
        for particle in particles where particle.age >= particle.lifetime {
            events.append(event(for: particle, kind: .death))
        }
        particles.removeAll { $0.age >= $0.lifetime }
    }

    /// Camera-facing axes are expressed in emitter-local coordinates.
    struct Batch { let image: Int; var vertices: [KabeShaderVertex] }

    private func frameFor(_ particle: Particle, sequence: AnimatedTexture)
        -> (image: Int, uv: simd_float3x3, nextImage: Int?, nextUV: simd_float3x3?, blend: Float) {
        guard let sprite = sequence.sprite, !sprite.frames.isEmpty else { return (0, sequence.images[0].uv, nil, nil, 0) }
        let progress = particle.age / max(0.0001, particle.lifetime) * sequenceMultiplier
        let count = sprite.frames.count
        var index = 0, nextIndex: Int? = nil, blend: Float = 0
        switch animationMode {
        case "randomframe":
            index = Int(wpeParticleRandom(particle.seed, 0x5eed) * Float(count)) % count
        case "once":
            index = min(count - 1, max(0, Int(progress * Float(count))))
        default:
            let position = max(0, progress * Float(count))
            index = Int(position.rounded(.down)) % count
            nextIndex = (index + 1) % count
            blend = position - position.rounded(.down)
        }
        let frame = sprite.frames[index]
        if let nextIndex, !noFrameBlending, blend > 0.0001, animationMode != "once" {
            let next = sprite.frames[nextIndex]
            return (frame.imageId, frame.uvTransform, next.imageId, next.uvTransform, blend)
        }
        return (frame.imageId, frame.uvTransform, nil, nil, 0)
    }

    func batches(
        right: SIMD3<Float>, up: SIMD3<Float>, sequence: AnimatedTexture,
        world: simd_float4x4 = matrix_identity_float4x4,
        canvasCenter: SIMD2<Float> = SIMD2<Float>(960, 540)
    ) -> [Batch] {
        guard !particles.isEmpty else { return [] }
        var output: [Batch] = []
        for renderer in compiledRenderers {
            let mode = renderer.mode
            let baseRight = renderer.orientationWorldSpace ? right : SIMD3<Float>(1, 0, 0)
            let baseUp = renderer.orientationWorldSpace ? up : SIMD3<Float>(0, 1, 0)
            var ropeSamples: [(position: SIMD3<Float>, color: SIMD4<Float>, width: Float)] = []
            func appendQuadUV(_ image: Int, _ transform: simd_float3x3,
                              _ c0: SIMD3<Float>, _ c1: SIMD3<Float>, _ c2: SIMD3<Float>, _ c3: SIMD3<Float>,
                              _ col0: SIMD4<Float>, _ col1: SIMD4<Float>, _ col2: SIMD4<Float>, _ col3: SIMD4<Float>,
                              v0: Float = 1, v1: Float = 0) {
                if output.last?.image != image {
                    var b = Batch(image: image, vertices: [])
                    b.vertices.reserveCapacity(particles.count * 6)
                    output.append(b)
                }
                let t0 = transform * SIMD3<Float>(0, v0, 1)
                let t1 = transform * SIMD3<Float>(1, v0, 1)
                let t2 = transform * SIMD3<Float>(1, v1, 1)
                let t3 = transform * SIMD3<Float>(0, v1, 1)
                let idx = output.count - 1
                output[idx].vertices.append(.init(position: c0, texCoord: [t0.x, t0.y], color: col0))
                output[idx].vertices.append(.init(position: c1, texCoord: [t1.x, t1.y], color: col1))
                output[idx].vertices.append(.init(position: c2, texCoord: [t2.x, t2.y], color: col2))
                output[idx].vertices.append(.init(position: c0, texCoord: [t0.x, t0.y], color: col0))
                output[idx].vertices.append(.init(position: c2, texCoord: [t2.x, t2.y], color: col2))
                output[idx].vertices.append(.init(position: c3, texCoord: [t3.x, t3.y], color: col3))
            }
            func appendQuad(_ image: Int, _ transform: simd_float3x3,
                            _ c0: SIMD3<Float>, _ c1: SIMD3<Float>, _ c2: SIMD3<Float>, _ c3: SIMD3<Float>,
                            _ col0: SIMD4<Float>, _ col1: SIMD4<Float>, _ col2: SIMD4<Float>, _ col3: SIMD4<Float>) {
                appendQuadUV(image, transform, c0, c1, c2, c3, col0, col1, col2, col3)
            }

            func projectCorner(_ local: SIMD3<Float>) -> SIMD3<Float> {
                guard perspective else { return local }
                let world4 = world * SIMD4(local, 1)
                let depth = 1000 - world4.z
                guard depth > 10 else { return local }
                let perspectiveScale = 1000 / depth
                let projected = canvasCenter + (SIMD2<Float>(world4.x, world4.y) - canvasCenter) * perspectiveScale
                let local4 = world.inverse * SIMD4(projected.x, projected.y, 0, 1)
                return SIMD3(local4.x, local4.y, local4.z)
            }
            func appendProjectedQuad(_ image: Int, _ transform: simd_float3x3,
                                     _ c0: SIMD3<Float>, _ c1: SIMD3<Float>, _ c2: SIMD3<Float>, _ c3: SIMD3<Float>,
                                     _ col0: SIMD4<Float>, _ col1: SIMD4<Float>, _ col2: SIMD4<Float>, _ col3: SIMD4<Float>) {
                appendQuad(image, transform, projectCorner(c0), projectCorner(c1), projectCorner(c2), projectCorner(c3), col0, col1, col2, col3)
            }

            for particle in particles {
                if perspective {
                    let centerWorld = world * SIMD4(particle.p, 1)
                    if 1000 - centerWorld.z <= 10 { continue }
                }
                let alpha = max(0, min(1, particle.alpha))
                let color = SIMD4(particle.color, alpha)
                let animated = frameFor(particle, sequence: sequence)
                if mode == "rope" || mode == "ropetrail" {
                    // Ropes connect particles in spawn order. Catmull-Rom subdivision reproduces the
                    // smooth rope strips emitted by the Windows shader without needing a geometry shader.
                    ropeSamples.append((particle.p, color, max(0.001, particle.size)))
                    continue
                }
                let cs = cos(particle.rotation.z), sn = sin(particle.rotation.z), halfWidth = particle.size * 0.5
                var x = (baseRight * cs + baseUp * sn) * halfWidth
                var y = (-baseRight * sn + baseUp * cs) * halfWidth
                var center = particle.p
                if mode == "spritetrail", simd_length(particle.v) > 0.001 {
                    let a = simd_dot(particle.v, baseRight), b = simd_dot(particle.v, baseUp)
                    let projectedLength = max(0.001, hypot(a, b))
                    let dx = a / projectedLength, dy = b / projectedLength
                    let direction = baseRight * dx + baseUp * dy
                    let perpendicular = baseRight * -dy + baseUp * dx
                    let idealLength = simd_length(particle.v) * renderer.length
                    let minimumVisibleLength = max(renderer.minLength, particle.size)
                    let maximumVisibleLength = max(renderer.maxLength, particle.size)
                    let trailLength = min(maximumVisibleLength, max(minimumVisibleLength, idealLength))
                    // WPE evaluates ideal trail length in particle-space speed, but renders that length
                    // after layer transformation. Compensate for the layer scale along the trail direction;
                    // this is essential for systems such as rainperspective whose scale is ~0.14.
                    let transformed4 = world * SIMD4(direction, 0)
                    let transformed = SIMD3(transformed4.x, transformed4.y, transformed4.z)
                    let scaleAlongDirection = max(0.0001, simd_length(transformed) / max(0.0001, simd_length(direction)))
                    let halfTrail = trailLength * 0.5 / scaleAlongDirection
                    center -= direction * halfTrail
                    x = perpendicular * halfWidth
                    y = direction * halfTrail
                }
                var firstColor = color
                firstColor.w *= 1 - animated.blend
                appendProjectedQuad(animated.image, animated.uv,
                                    center - x - y, center + x - y, center + x + y, center - x + y,
                                    firstColor, firstColor, firstColor, firstColor)
                if let nextImage = animated.nextImage, let nextUV = animated.nextUV, nextImage == animated.image {
                    var nextColor = color
                    nextColor.w *= animated.blend
                    appendProjectedQuad(animated.image, nextUV,
                                        center - x - y, center + x - y, center + x + y, center - x + y,
                                        nextColor, nextColor, nextColor, nextColor)
                }
            }

            if (mode == "rope" || mode == "ropetrail"), ropeSamples.count > 1 {
                let first = frameFor(particles[0], sequence: sequence)
                let segmentCount = ropeSamples.count - 1
                let subdivisions = max(1, renderer.subdivision)
                let totalSteps = Float(segmentCount * subdivisions)
                let uvSpan = max(0.25, renderer.uvScale * max(0.5, sequenceMultiplier))
                func point(_ i: Int) -> SIMD3<Float> { ropeSamples[min(ropeSamples.count - 1, max(0, i))].position }
                func sample(_ i: Int) -> (position: SIMD3<Float>, color: SIMD4<Float>, width: Float) { ropeSamples[min(ropeSamples.count - 1, max(0, i))] }
                var prevLeft: SIMD3<Float>?, prevRight: SIMD3<Float>?
                var prevColor = SIMD4<Float>.zero
                var prevV: Float = 0
                var lastNormal = baseRight
                for i in 0..<segmentCount {
                    let p0 = point(i - 1), p1 = point(i), p2 = point(i + 1), p3 = point(i + 2)
                    let a = sample(i), b = sample(i + 1)
                    // Precompute Catmull-Rom polynomial coefficients once per segment.
                    let k0: SIMD3<Float> = p1 * 2
                    let k1: SIMD3<Float> = p2 - p0
                    let k2: SIMD3<Float> = p0 * 2 - p1 * 5 + p2 * 4 - p3
                    let k3: SIMD3<Float> = (p1 - p2) * 3 + p3 - p0
                    let startSub = (i == 0) ? 0 : 1
                    for s in startSub...subdivisions {
                        let u = Float(s) / Float(subdivisions)
                        let u2 = u * u, u3 = u2 * u
                        let position: SIMD3<Float> = (k0 + k1 * u + k2 * u2 + k3 * u3) * 0.5
                        // True analytical Catmull-Rom tangent for smooth, kink-free smoke ribbons.
                        let tangent: SIMD3<Float> = (k1 + k2 * (2 * u) + k3 * (3 * u2)) * 0.5
                        let tx = simd_dot(tangent, baseRight), ty = simd_dot(tangent, baseUp)
                        let tangentLength = hypot(tx, ty)
                        let normal: SIMD3<Float>
                        if tangentLength > 0.001 {
                            let invLen: Float = 1 / tangentLength
                            let nx: Float = -ty * invLen
                            let ny: Float = tx * invLen
                            normal = baseRight * nx + baseUp * ny
                            lastNormal = normal
                        } else {
                            normal = lastNormal
                        }
                        let globalFrac = (Float(i * subdivisions + s)) / max(1, totalSteps)
                        // Soft end-cap fade so smoke plumes dissolve smoothly at both ends.
                        let endFade = min(1, globalFrac / 0.12) * min(1, (1 - globalFrac) / 0.15)
                        var color = a.color + (b.color - a.color) * u
                        color.w *= endFade
                        // In WPE rope shaders, particle size represents the spline half-width radius.
                        let halfWidth = a.width + (b.width - a.width) * u
                        let left = projectCorner(position - normal * halfWidth)
                        let right = projectCorner(position + normal * halfWidth)
                        let vCoord = globalFrac * uvSpan
                        if let l0 = prevLeft, let r0 = prevRight {
                            appendQuadUV(first.image, first.uv, l0, r0, right, left, prevColor, prevColor, color, color, v0: prevV, v1: vCoord)
                        }
                        prevLeft = left; prevRight = right; prevColor = color; prevV = vCoord
                    }
                }
            }
        }
        return output
    }
}
