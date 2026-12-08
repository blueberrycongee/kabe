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
        let hasSign: Bool
        let hasRadialSpeed: Bool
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

    private enum AnimationMode {
        case sequence, randomFrame, once
    }

    private enum RendererMode {
        case sprite, spriteTrail, rope, ropeTrail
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
        let mode: RendererMode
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
    private var compiledRenderers: [CompiledRenderer] = [.init(mode: .sprite, length: 0.05, minLength: 0, maxLength: 10, subdivision: 3, segments: 8, uvScale: 1, orientationWorldSpace: false)]
    private var instanceOverride = InstanceOverride()
    private var rawInstanceOverride: SceneFields?
    private var worldSpace = false, perspective = false, noFrameBlending = false, trackEvents = false
    private var startTime: Float = 0
    private var maxCount = 1000
    private var animationMode: AnimationMode = .sequence, sequenceMultiplier: Float = 1
    private var sequenceCursor: [Int: Int] = [:]
    private var centersScratch: SceneParticleOperators.Centers = [0: .zero]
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
        switch f.get("animationmode", "sequence") {
        case "randomframe": animationMode = .randomFrame
        case "once": animationMode = .once
        default: animationMode = .sequence
        }
        sequenceMultiplier = max(0, f.get("sequencemultiplier", Float(1)))
        trackEvents = f.entries("children").contains { child in
            let childType = child.get("type", "static")
            return childType == "eventspawn" || childType == "eventdeath"
        }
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
            let sign = e.get("sign", SIMD3<Float>.zero)
            let speedMin = e.get("speedmin", Float.zero)
            let speedMax = e.get("speedmax", Float.zero)
            return CompiledEmitter(
                isBox: isBox,
                origin: e.get("origin", SIMD3<Float>.zero),
                distanceMin: dMin,
                distanceMax: dMax,
                directions: e.get("directions", SIMD3<Float>.one),
                sign: sign,
                hasSign: sign.x != 0 || sign.y != 0 || sign.z != 0,
                hasRadialSpeed: speedMin != 0 || speedMax != 0,
                rate: max(0, e.get("rate", Float(5))),
                instantaneous: max(0, e.get("instantaneous", 0)),
                controlPoint: max(0, e.get("controlpoint", 0)),
                speedMin: speedMin,
                speedMax: speedMax,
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
        compiledRenderers = rawRenderers.isEmpty ? [CompiledRenderer(mode: .sprite, length: 0.05, minLength: 0, maxLength: 10, subdivision: 3, segments: 8, uvScale: 1, orientationWorldSpace: false)] : rawRenderers.map { r in
            let mode: RendererMode
            switch r.get("name", "sprite") {
            case "spritetrail": mode = .spriteTrail
            case "rope": mode = .rope
            case "ropetrail": mode = .ropeTrail
            default: mode = .sprite
            }
            return CompiledRenderer(
                mode: mode,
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
        let u = unit()
        let t = exponent == 1 ? u : pow(u, max(0.0001, exponent))
        return lo + (hi - lo) * t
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
            if e.hasRadialSpeed {
                let lenSq = simd_length_squared(offset)
                if lenSq > 1e-8 { radial = offset / sqrt(lenSq) }
            }
        } else {
            let theta = unit() * 2 * .pi
            var sn: Float = 0, cs: Float = 0
            __sincosf(theta, &sn, &cs)
            var axis: SIMD3<Float>
            if perspective {
                let z = unit() * 2 - 1, xy = sqrt(max(0, 1 - z * z))
                axis = SIMD3(xy * cs, xy * sn, z) * e.directions
            } else {
                axis = SIMD3(cs, sn, 0) * e.directions
            }
            if e.hasSign {
                if e.sign.x != 0 { axis.x = abs(axis.x) * e.sign.x }
                if e.sign.y != 0 { axis.y = abs(axis.y) * e.sign.y }
                if e.sign.z != 0 { axis.z = abs(axis.z) * e.sign.z }
            }
            // Orthographic systems emit in a disk; perspective systems emit in a volume sphere.
            let shapeRandom = perspective ? cbrtf(unit()) : sqrt(unit())
            let radius = e.distanceMin.x + (e.distanceMax.x - e.distanceMin.x) * shapeRandom
            let offset = axis * radius
            particle.p = origin + offset
            if e.hasRadialSpeed {
                let lenSq = simd_length_squared(axis)
                if lenSq > 1e-8 { radial = axis / sqrt(lenSq) }
            }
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
                let u = unit()
                let r = exponent == 1 ? u : pow(u, max(0.0001, exponent))
                particle.color = lo + (hi - lo) * r
            case .mapAroundControlPoint(let controlPoint, let count, let speedMin, let speedMax):
                let index = sequenceCursor[initializerIndex] ?? 0
                sequenceCursor[initializerIndex] = (index + 1) % max(1, count)
                let angle = Float(index) / Float(max(1, count)) * 2 * .pi
                let center = centers[controlPoint] ?? center
                let original = particle.p - center
                let radius = max(0.0001, hypot(original.x, original.y))
                var sa: Float = 0, ca: Float = 0
                __sincosf(angle, &sa, &ca)
                particle.p = center + SIMD3(ca * radius, sa * radius, original.z)
                let tangent = SIMD3(-sa, ca, 0), outward = SIMD3(ca, sa, 0)
                let speed = vector(speedMin, speedMax)
                particle.v += tangent * speed.x + outward * speed.y + SIMD3(0, 0, speed.z)
            case .mapBetweenControlPoints(let start, let end, let count, let speedMin, let speedMax):
                let index = sequenceCursor[initializerIndex] ?? 0
                sequenceCursor[initializerIndex] = (index + 1) % max(1, count)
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

    private static func event(for particle: Particle, kind: ParticleEventKind) -> ParticleEvent {
        ParticleEvent(kind: kind, id: particle.id, position: particle.p, velocity: particle.v, color: particle.color,
                      size: particle.size, alpha: particle.alpha, rotation: particle.rotation)
    }

    mutating func advance(
        _ delta: Float, cursor: SIMD3<Float>, emitter: simd_float4x4, audio: AudioSpectrumSnapshot = .silent
    ) {
        compileIfNeeded()
        if !events.isEmpty { events.removeAll(keepingCapacity: true) }
        if let previousEmitter, worldSpace, previousEmitter != emitter {
            let relative = emitter.inverse * previousEmitter
            particles.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    let p = relative * SIMD4(buf[i].p, 1), v = relative * SIMD4(buf[i].v, 0)
                    buf[i].p = [p.x, p.y, p.z]; buf[i].v = [v.x, v.y, v.z]
                }
            }
        }
        previousEmitter = emitter

        centersScratch.removeAll(keepingCapacity: true)
        centersScratch[0] = .zero
        for (index, position) in instanceOverride.controlPoints { centersScratch[index] = position }
        var emitterInverse: simd_float4x4?
        for cp in compiledControlPoints {
            var center = cp.offset
            if cp.lockToCursor {
                center = cursor + cp.offset
            } else if cp.worldSpace {
                let inv = emitterInverse ?? {
                    let computed = emitter.inverse
                    emitterInverse = computed
                    return computed
                }()
                let local = inv * SIMD4(cp.offset, 1)
                center = SIMD3(local.x, local.y, local.z)
            }
            if instanceOverride.controlPoints[cp.id] == nil { centersScratch[cp.id] = center }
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
        let effectiveMax = min(100_000, max(1, Int((Float(maxCount) * max(1, instanceOverride.count)).rounded())))
        let countMultiplier = instanceOverride.count
        let speedScale = instanceOverride.speed
        let shouldTrackEvents = trackEvents
        let ops = operators

        for _ in 0..<steps {
            if emissionEnabled {
                for i in 0..<compiledEmitters.count {
                    let e = compiledEmitters[i]
                    emitterClocks[i] += h
                    let localTime = emitterClocks[i] - e.delay
                    guard localTime >= 0, e.duration == 0 || localTime <= e.duration else { continue }
                    let audioScale = audioEmissionFactor(for: e, audio: audio)
                    var addition = e.rate * countMultiplier * audioScale * h
                    if !instantaneousDone[i] {
                        addition += Float(e.instantaneous)
                        instantaneousDone[i] = true
                    }
                    credits[i] += addition
                    if !credits[i].isFinite { credits[i] = Float(effectiveMax) }
                    let whole = credits[i].rounded(.down)
                    var n = Int(min(Float(effectiveMax), whole))
                    credits[i] -= whole
                    if e.onePerFrame { n = min(n, 1) }
                    let center = centersScratch[e.controlPoint] ?? .zero
                    let spawnCount = max(0, min(n, effectiveMax - particles.count))
                    if spawnCount > 0 {
                        if particles.capacity < particles.count + spawnCount {
                            particles.reserveCapacity(min(effectiveMax, max(particles.count + spawnCount, particles.capacity * 2)))
                        }
                        for _ in 0..<spawnCount {
                            let particle = spawn(e, center, centers: centersScratch)
                            particles.append(particle)
                            hasEmitted = true
                            if shouldTrackEvents {
                                events.append(Self.event(for: particle, kind: .spawn))
                            }
                        }
                    }
                }
            }
            started = true
            let currentCount = particles.count
            if currentCount > 0 {
                let centers = centersScratch
                let stepTime = elapsed
                var writeIndex = 0
                var localDeathEvents: [ParticleEvent] = []
                particles.withUnsafeMutableBufferPointer { buf in
                    for readIndex in 0..<currentCount {
                        ops.advance(&buf[readIndex], by: h, time: stepTime, centers: centers, speedScale: speedScale)
                        if buf[readIndex].age >= buf[readIndex].lifetime {
                            if shouldTrackEvents {
                                localDeathEvents.append(Self.event(for: buf[readIndex], kind: .death))
                            }
                        } else {
                            if writeIndex != readIndex {
                                buf[writeIndex] = buf[readIndex]
                            }
                            writeIndex += 1
                        }
                    }
                }
                if !localDeathEvents.isEmpty {
                    events.append(contentsOf: localDeathEvents)
                }
                if writeIndex < currentCount {
                    particles.removeLast(currentCount - writeIndex)
                }
            }
            elapsed += h
        }
    }

    /// Camera-facing axes are expressed in emitter-local coordinates.
    struct Batch { let image: Int; var vertices: [KabeShaderVertex] }

    private struct PrecomputedFrame {
        let imageId: Int
        let uv0, uv1, uv2, uv3: SIMD2<Float>
        let transform: simd_float3x3

        @inline(__always)
        init(imageId: Int, transform: simd_float3x3) {
            self.imageId = imageId
            self.transform = transform
            let c0 = SIMD2<Float>(transform.columns.0.x, transform.columns.0.y)
            let c1 = SIMD2<Float>(transform.columns.1.x, transform.columns.1.y)
            let c2 = SIMD2<Float>(transform.columns.2.x, transform.columns.2.y)
            self.uv0 = c1 + c2
            self.uv1 = c0 + c1 + c2
            self.uv2 = c0 + c2
            self.uv3 = c2
        }
    }

    @inline(__always)
    private func frameIndicesFor(_ particle: Particle, frameCount: Int)
        -> (index: Int, nextIndex: Int, blend: Float) {
        if frameCount <= 1 { return (0, -1, 0) }
        switch animationMode {
        case .randomFrame:
            let index = Int(wpeParticleRandom(particle.seed, 0x5eed) * Float(frameCount)) % frameCount
            return (index, -1, 0)
        case .once:
            let progress = particle.age / max(0.0001, particle.lifetime) * sequenceMultiplier
            let index = min(frameCount - 1, max(0, Int(progress * Float(frameCount))))
            return (index, -1, 0)
        case .sequence:
            let progress = particle.age / max(0.0001, particle.lifetime) * sequenceMultiplier
            let position = max(0, progress * Float(frameCount))
            let floored = position.rounded(.down)
            let index = Int(floored) % frameCount
            let blend = position - floored
            if !noFrameBlending && blend > 0.0001 {
                return (index, (index + 1) % frameCount, blend)
            }
            return (index, -1, 0)
        }
    }

    func batches(
        right: SIMD3<Float>, up: SIMD3<Float>, sequence: AnimatedTexture,
        world: simd_float4x4 = matrix_identity_float4x4,
        canvasCenter: SIMD2<Float> = SIMD2<Float>(960, 540)
    ) -> [Batch] {
        let particleCount = particles.count
        guard particleCount > 0 else { return [] }

        // Precompute frame UV corners once per frame instead of 4 3x3 matmuls per particle.
        let precomputedFrames: [PrecomputedFrame]
        var singleImageId: Int?
        if let sprite = sequence.sprite, !sprite.frames.isEmpty {
            let frames = sprite.frames
            var list: [PrecomputedFrame] = []
            list.reserveCapacity(frames.count)
            let firstImage = frames[0].imageId
            var allSameImage = true
            for frame in frames {
                if frame.imageId != firstImage { allSameImage = false }
                list.append(PrecomputedFrame(imageId: frame.imageId, transform: frame.uvTransform))
            }
            precomputedFrames = list
            singleImageId = allSameImage ? firstImage : nil
        } else {
            precomputedFrames = [PrecomputedFrame(imageId: 0, transform: sequence.images[0].uv)]
            singleImageId = 0
        }
        let frameCount = precomputedFrames.count
        let mayBlendFrames = frameCount > 1 && !noFrameBlending && animationMode == .sequence

        // Hoist world & world.inverse matrix columns outside the particle loop (avoids 4x 4x4 inversions per particle).
        let isPerspective = perspective
        let w0 = SIMD3<Float>(world.columns.0.x, world.columns.0.y, world.columns.0.z)
        let w1 = SIMD3<Float>(world.columns.1.x, world.columns.1.y, world.columns.1.z)
        let w2 = SIMD3<Float>(world.columns.2.x, world.columns.2.y, world.columns.2.z)
        let w3 = SIMD3<Float>(world.columns.3.x, world.columns.3.y, world.columns.3.z)
        let worldInverse = isPerspective ? world.inverse : matrix_identity_float4x4
        let inv0 = SIMD3<Float>(worldInverse.columns.0.x, worldInverse.columns.0.y, worldInverse.columns.0.z)
        let inv1 = SIMD3<Float>(worldInverse.columns.1.x, worldInverse.columns.1.y, worldInverse.columns.1.z)
        let inv3 = SIMD3<Float>(worldInverse.columns.3.x, worldInverse.columns.3.y, worldInverse.columns.3.z)

        @inline(__always)
        func projectPoint(_ local: SIMD3<Float>) -> SIMD3<Float> {
            let worldP = w0 * local.x + w1 * local.y + w2 * local.z + w3
            let depth = 1000 - worldP.z
            guard depth > 10 else { return local }
            let scale = 1000 / depth
            let px = canvasCenter.x + (worldP.x - canvasCenter.x) * scale
            let py = canvasCenter.y + (worldP.y - canvasCenter.y) * scale
            return inv0 * px + inv1 * py + inv3
        }

        @inline(__always)
        func projectWorldPoint(_ worldP: SIMD3<Float>, fallbackLocal: SIMD3<Float>) -> SIMD3<Float> {
            let depth = 1000 - worldP.z
            guard depth > 10 else { return fallbackLocal }
            let scale = 1000 / depth
            let px = canvasCenter.x + (worldP.x - canvasCenter.x) * scale
            let py = canvasCenter.y + (worldP.y - canvasCenter.y) * scale
            return inv0 * px + inv1 * py + inv3
        }

        var output: [Batch] = []
        output.reserveCapacity(compiledRenderers.count)

        for renderer in compiledRenderers {
            let mode = renderer.mode
            let baseRight = renderer.orientationWorldSpace ? right : SIMD3<Float>(1, 0, 0)
            let baseUp = renderer.orientationWorldSpace ? up : SIMD3<Float>(0, 1, 0)

            if mode == .rope || mode == .ropeTrail {
                var ropeSamples: [(position: SIMD3<Float>, color: SIMD4<Float>, width: Float)] = []
                ropeSamples.reserveCapacity(particleCount)
                for particle in particles {
                    if isPerspective {
                        let wz = w0.z * particle.p.x + w1.z * particle.p.y + w2.z * particle.p.z + w3.z
                        if 1000 - wz <= 10 { continue }
                    }
                    let alpha = max(0, min(1, particle.alpha))
                    ropeSamples.append((particle.p, SIMD4(particle.color, alpha), max(0.001, particle.size)))
                }
                guard ropeSamples.count > 1 else { continue }
                let firstFrame = precomputedFrames[frameIndicesFor(particles[0], frameCount: frameCount).index]
                let transform = firstFrame.transform
                let segmentCount = ropeSamples.count - 1
                let subdivisions = max(1, renderer.subdivision)
                let totalSteps = Float(segmentCount * subdivisions)
                let uvSpan = max(0.25, renderer.uvScale * max(0.5, sequenceMultiplier))

                var vertices: [KabeShaderVertex] = []
                vertices.reserveCapacity(segmentCount * subdivisions * 6)
                var prevLeft: SIMD3<Float>?, prevRight: SIMD3<Float>?
                var prevColor = SIMD4<Float>.zero
                var prevV: Float = 0
                var lastNormal = baseRight
                let lastSampleIdx = ropeSamples.count - 1

                for i in 0..<segmentCount {
                    let p0 = ropeSamples[max(0, i - 1)].position
                    let a = ropeSamples[i]
                    let b = ropeSamples[i + 1]
                    let p1 = a.position, p2 = b.position
                    let p3 = ropeSamples[min(lastSampleIdx, i + 2)].position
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
                        let rawLeft = position - normal * halfWidth
                        let rawRight = position + normal * halfWidth
                        let left = isPerspective ? projectPoint(rawLeft) : rawLeft
                        let rightPt = isPerspective ? projectPoint(rawRight) : rawRight
                        let vCoord = globalFrac * uvSpan
                        if let l0 = prevLeft, let r0 = prevRight {
                            let t0 = transform * SIMD3<Float>(0, prevV, 1)
                            let t1 = transform * SIMD3<Float>(1, prevV, 1)
                            let t2 = transform * SIMD3<Float>(1, vCoord, 1)
                            let t3 = transform * SIMD3<Float>(0, vCoord, 1)
                            let uv0 = SIMD2<Float>(t0.x, t0.y), uv1 = SIMD2<Float>(t1.x, t1.y)
                            let uv2 = SIMD2<Float>(t2.x, t2.y), uv3 = SIMD2<Float>(t3.x, t3.y)
                            vertices.append(.init(position: l0, texCoord: uv0, color: prevColor))
                            vertices.append(.init(position: r0, texCoord: uv1, color: prevColor))
                            vertices.append(.init(position: rightPt, texCoord: uv2, color: color))
                            vertices.append(.init(position: l0, texCoord: uv0, color: prevColor))
                            vertices.append(.init(position: rightPt, texCoord: uv2, color: color))
                            vertices.append(.init(position: left, texCoord: uv3, color: color))
                        }
                        prevLeft = left; prevRight = rightPt; prevColor = color; prevV = vCoord
                    }
                }
                if !vertices.isEmpty {
                    output.append(Batch(image: firstFrame.imageId, vertices: vertices))
                }
                continue
            }

            // Sprite / SpriteTrail path: precompute world-space basis vectors once for the frame.
            let isTrail = (mode == .spriteTrail)
            let worldBaseRight = w0 * baseRight.x + w1 * baseRight.y + w2 * baseRight.z
            let worldBaseUp = w0 * baseUp.x + w1 * baseUp.y + w2 * baseUp.z
            let planarWorldBasis = abs(worldBaseRight.z) < 1e-6 && abs(worldBaseUp.z) < 1e-6
            let invWorldRight = inv0 * worldBaseRight.x + inv1 * worldBaseRight.y
            let invWorldUp = inv0 * worldBaseUp.x + inv1 * worldBaseUp.y
            let maxVerts = particleCount * (mayBlendFrames ? 12 : 6)

            if let targetImageId = singleImageId {
                // Fast contiguous single-buffer path: zero closure boxing, zero per-vertex capacity checks.
                let vertices = Array<KabeShaderVertex>(unsafeUninitializedCapacity: maxVerts) { buffer, initializedCount in
                    guard let basePtr = buffer.baseAddress else { initializedCount = 0; return }
                    var cursor = 0
                    particles.withUnsafeBufferPointer { pBuf in
                        precomputedFrames.withUnsafeBufferPointer { fBuf in
                            for idx in 0..<pBuf.count {
                                let particle = pBuf[idx]
                                let alpha = max(0, min(1, particle.alpha))
                                if alpha <= 0.001 || particle.size <= 0.01 { continue }

                                let c0, c1, c2, c3: SIMD3<Float>
                                let halfWidth = particle.size * 0.5
                                let rotZ = particle.rotation.z

                                if !isTrail && rotZ == 0 && isPerspective && planarWorldBasis {
                                    // Hot path for screen-aligned perspective sprites (e.g. 25,000-particle rain).
                                    let p = particle.p
                                    let wc = w0 * p.x + w1 * p.y + w2 * p.z + w3
                                    let centerDepth = 1000 - wc.z
                                    if centerDepth <= 10 { continue }
                                    let scale = 1000 / centerDepth
                                    let pcx = canvasCenter.x + (wc.x - canvasCenter.x) * scale
                                    let pcy = canvasCenter.y + (wc.y - canvasCenter.y) * scale
                                    let lc = inv0 * pcx + inv1 * pcy + inv3
                                    let scaledHalf = halfWidth * scale
                                    let lx = invWorldRight * scaledHalf
                                    let ly = invWorldUp * scaledHalf
                                    c0 = lc - lx - ly
                                    c1 = lc + lx - ly
                                    c2 = lc + lx + ly
                                    c3 = lc - lx + ly
                                } else {
                                    var center = particle.p
                                    var x: SIMD3<Float>
                                    var y: SIMD3<Float>
                                    var rotated = false

                                    if isTrail {
                                        let speedSq = simd_length_squared(particle.v)
                                        if speedSq > 1e-6 {
                                            let speed = sqrt(speedSq)
                                            let a = simd_dot(particle.v, baseRight), b = simd_dot(particle.v, baseUp)
                                            let projectedLength = max(0.001, hypot(a, b))
                                            let invProj = 1 / projectedLength
                                            let dx = a * invProj, dy = b * invProj
                                            let direction = baseRight * dx + baseUp * dy
                                            let perpendicular = baseRight * -dy + baseUp * dx
                                            let idealLength = speed * renderer.length
                                            let minimumVisibleLength = max(renderer.minLength, particle.size)
                                            let maximumVisibleLength = max(renderer.maxLength, particle.size)
                                            let trailLength = min(maximumVisibleLength, max(minimumVisibleLength, idealLength))
                                            let transformed = w0 * direction.x + w1 * direction.y + w2 * direction.z
                                            let scaleAlongDirection = max(0.0001, simd_length(transformed) / max(0.0001, simd_length(direction)))
                                            let halfTrail = trailLength * 0.5 / scaleAlongDirection
                                            center -= direction * halfTrail
                                            x = perpendicular * halfWidth
                                            y = direction * halfTrail
                                            rotated = true
                                        } else if rotZ == 0 {
                                            x = baseRight * halfWidth
                                            y = baseUp * halfWidth
                                        } else {
                                            var sn: Float = 0, cs: Float = 0
                                            __sincosf(rotZ, &sn, &cs)
                                            x = (baseRight * cs + baseUp * sn) * halfWidth
                                            y = (-baseRight * sn + baseUp * cs) * halfWidth
                                            rotated = true
                                        }
                                    } else if rotZ == 0 {
                                        x = baseRight * halfWidth
                                        y = baseUp * halfWidth
                                    } else {
                                        var sn: Float = 0, cs: Float = 0
                                        __sincosf(rotZ, &sn, &cs)
                                        x = (baseRight * cs + baseUp * sn) * halfWidth
                                        y = (-baseRight * sn + baseUp * cs) * halfWidth
                                        rotated = true
                                    }

                                    if isPerspective {
                                        let wc = w0 * center.x + w1 * center.y + w2 * center.z + w3
                                        let centerDepth = 1000 - wc.z
                                        if centerDepth <= 10 { continue }

                                        if planarWorldBasis {
                                            let scale = 1000 / centerDepth
                                            let pcx = canvasCenter.x + (wc.x - canvasCenter.x) * scale
                                            let pcy = canvasCenter.y + (wc.y - canvasCenter.y) * scale
                                            let wx: SIMD3<Float>
                                            let wy: SIMD3<Float>
                                            if !rotated {
                                                wx = worldBaseRight * halfWidth
                                                wy = worldBaseUp * halfWidth
                                            } else {
                                                wx = w0 * x.x + w1 * x.y + w2 * x.z
                                                wy = w0 * y.x + w1 * y.y + w2 * y.z
                                            }
                                            let lc = inv0 * pcx + inv1 * pcy + inv3
                                            let lx = inv0 * (wx.x * scale) + inv1 * (wx.y * scale)
                                            let ly = inv0 * (wy.x * scale) + inv1 * (wy.y * scale)
                                            c0 = lc - lx - ly
                                            c1 = lc + lx - ly
                                            c2 = lc + lx + ly
                                            c3 = lc - lx + ly
                                        } else {
                                            let wx = w0 * x.x + w1 * x.y + w2 * x.z
                                            let wy = w0 * y.x + w1 * y.y + w2 * y.z
                                            c0 = projectWorldPoint(wc - wx - wy, fallbackLocal: center - x - y)
                                            c1 = projectWorldPoint(wc + wx - wy, fallbackLocal: center + x - y)
                                            c2 = projectWorldPoint(wc + wx + wy, fallbackLocal: center + x + y)
                                            c3 = projectWorldPoint(wc - wx + wy, fallbackLocal: center - x + y)
                                        }
                                    } else {
                                        c0 = center - x - y
                                        c1 = center + x - y
                                        c2 = center + x + y
                                        c3 = center - x + y
                                    }
                                }

                                let fi = frameIndicesFor(particle, frameCount: frameCount)
                                let frame = fBuf[fi.index]
                                let firstColor = SIMD4(particle.color, alpha * (1 - fi.blend))
                                let v0 = KabeShaderVertex(position: c0, texCoord: frame.uv0, color: firstColor)
                                let v2 = KabeShaderVertex(position: c2, texCoord: frame.uv2, color: firstColor)
                                (basePtr + cursor + 0).initialize(to: v0)
                                (basePtr + cursor + 1).initialize(to: .init(position: c1, texCoord: frame.uv1, color: firstColor))
                                (basePtr + cursor + 2).initialize(to: v2)
                                (basePtr + cursor + 3).initialize(to: v0)
                                (basePtr + cursor + 4).initialize(to: v2)
                                (basePtr + cursor + 5).initialize(to: .init(position: c3, texCoord: frame.uv3, color: firstColor))
                                cursor += 6

                                if fi.nextIndex >= 0 {
                                    let nextFrame = fBuf[fi.nextIndex]
                                    if nextFrame.imageId == frame.imageId {
                                        let nextColor = SIMD4(particle.color, alpha * fi.blend)
                                        let nv0 = KabeShaderVertex(position: c0, texCoord: nextFrame.uv0, color: nextColor)
                                        let nv2 = KabeShaderVertex(position: c2, texCoord: nextFrame.uv2, color: nextColor)
                                        (basePtr + cursor + 0).initialize(to: nv0)
                                        (basePtr + cursor + 1).initialize(to: .init(position: c1, texCoord: nextFrame.uv1, color: nextColor))
                                        (basePtr + cursor + 2).initialize(to: nv2)
                                        (basePtr + cursor + 3).initialize(to: nv0)
                                        (basePtr + cursor + 4).initialize(to: nv2)
                                        (basePtr + cursor + 5).initialize(to: .init(position: c3, texCoord: nextFrame.uv3, color: nextColor))
                                        cursor += 6
                                    }
                                }
                            }
                        }
                    }
                    initializedCount = cursor
                }
                if !vertices.isEmpty {
                    output.append(Batch(image: targetImageId, vertices: vertices))
                }
            } else {
                // Multi-page spritesheet path (multiple imageIds across frames).
                var currentImage = -1
                var currentVertices: [KabeShaderVertex] = []
                for particle in particles {
                    let alpha = max(0, min(1, particle.alpha))
                    if alpha <= 0.001 || particle.size <= 0.01 { continue }
                    if isPerspective {
                        let wz = w0.z * particle.p.x + w1.z * particle.p.y + w2.z * particle.p.z + w3.z
                        if 1000 - wz <= 10 { continue }
                    }
                    var center = particle.p
                    let halfWidth = particle.size * 0.5
                    let rotZ = particle.rotation.z
                    var x: SIMD3<Float>
                    var y: SIMD3<Float>
                    if isTrail, simd_length_squared(particle.v) > 1e-6 {
                        let speed = simd_length(particle.v)
                        let a = simd_dot(particle.v, baseRight), b = simd_dot(particle.v, baseUp)
                        let projectedLength = max(0.001, hypot(a, b))
                        let dx = a / projectedLength, dy = b / projectedLength
                        let direction = baseRight * dx + baseUp * dy
                        let perpendicular = baseRight * -dy + baseUp * dx
                        let idealLength = speed * renderer.length
                        let minimumVisibleLength = max(renderer.minLength, particle.size)
                        let maximumVisibleLength = max(renderer.maxLength, particle.size)
                        let trailLength = min(maximumVisibleLength, max(minimumVisibleLength, idealLength))
                        let transformed = w0 * direction.x + w1 * direction.y + w2 * direction.z
                        let scaleAlongDirection = max(0.0001, simd_length(transformed) / max(0.0001, simd_length(direction)))
                        let halfTrail = trailLength * 0.5 / scaleAlongDirection
                        center -= direction * halfTrail
                        x = perpendicular * halfWidth
                        y = direction * halfTrail
                    } else if rotZ == 0 {
                        x = baseRight * halfWidth
                        y = baseUp * halfWidth
                    } else {
                        var sn: Float = 0, cs: Float = 0
                        __sincosf(rotZ, &sn, &cs)
                        x = (baseRight * cs + baseUp * sn) * halfWidth
                        y = (-baseRight * sn + baseUp * cs) * halfWidth
                    }
                    let c0 = isPerspective ? projectPoint(center - x - y) : (center - x - y)
                    let c1 = isPerspective ? projectPoint(center + x - y) : (center + x - y)
                    let c2 = isPerspective ? projectPoint(center + x + y) : (center + x + y)
                    let c3 = isPerspective ? projectPoint(center - x + y) : (center - x + y)

                    let fi = frameIndicesFor(particle, frameCount: frameCount)
                    let frame = precomputedFrames[fi.index]
                    if currentImage != frame.imageId {
                        if !currentVertices.isEmpty {
                            output.append(Batch(image: currentImage, vertices: currentVertices))
                            currentVertices = []
                        }
                        currentImage = frame.imageId
                    }
                    let firstColor = SIMD4(particle.color, alpha * (1 - fi.blend))
                    currentVertices.append(.init(position: c0, texCoord: frame.uv0, color: firstColor))
                    currentVertices.append(.init(position: c1, texCoord: frame.uv1, color: firstColor))
                    currentVertices.append(.init(position: c2, texCoord: frame.uv2, color: firstColor))
                    currentVertices.append(.init(position: c0, texCoord: frame.uv0, color: firstColor))
                    currentVertices.append(.init(position: c2, texCoord: frame.uv2, color: firstColor))
                    currentVertices.append(.init(position: c3, texCoord: frame.uv3, color: firstColor))
                    if fi.nextIndex >= 0 {
                        let nextFrame = precomputedFrames[fi.nextIndex]
                        if nextFrame.imageId == frame.imageId {
                            let nextColor = SIMD4(particle.color, alpha * fi.blend)
                            currentVertices.append(.init(position: c0, texCoord: nextFrame.uv0, color: nextColor))
                            currentVertices.append(.init(position: c1, texCoord: nextFrame.uv1, color: nextColor))
                            currentVertices.append(.init(position: c2, texCoord: nextFrame.uv2, color: nextColor))
                            currentVertices.append(.init(position: c0, texCoord: nextFrame.uv0, color: nextColor))
                            currentVertices.append(.init(position: c2, texCoord: nextFrame.uv2, color: nextColor))
                            currentVertices.append(.init(position: c3, texCoord: nextFrame.uv3, color: nextColor))
                        }
                    }
                }
                if !currentVertices.isEmpty {
                    output.append(Batch(image: currentImage, vertices: currentVertices))
                }
            }
        }
        return output
    }
}
