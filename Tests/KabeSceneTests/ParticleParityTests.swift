import Foundation
import KabeAssets
import KabeShader
import Metal
import Testing
@testable import KabeScene
import simd

@Suite(.serialized) struct ParticleParityTests {
    private func bag(_ object: [String: Any]) throws -> SceneBag {
        let data = try JSONSerialization.data(withJSONObject: object)
        return SceneBag(try JSONDecoder().decode([String: ShaderValue].self, from: data))
    }

    private func animatedWhite() throws -> AnimatedTexture {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        return AnimatedTexture(images: [SceneTexture(texture)], sprite: nil, video: nil)
    }

    private func baseParticleDefinition(
        operators: [[String: Any]] = [], initializers: [[String: Any]] = [], renderer: [String: Any] = ["name": "sprite"],
        emitterExtra: [String: Any] = [:]
    ) -> [String: Any] {
        var emitter: [String: Any] = [
            "name": "sphererandom", "rate": 0, "instantaneous": 1,
            "distancemin": 0, "distancemax": 0, "directions": "1 1 0"
        ]
        emitter.merge(emitterExtra) { _, new in new }
        return [
            "maxcount": 8,
            "emitter": [emitter],
            "initializer": initializers,
            "operator": operators,
            "renderer": [renderer]
        ]
    }

    @Test func alphaFadeOutTimeIsStartOfFadeOutNotFadeDuration() throws {
        var system = SceneParticleSystem(definition: try bag(baseParticleDefinition(
            operators: [["name": "alphafade", "fadeintime": 0.2, "fadeouttime": 0.7]],
            initializers: [["name": "lifetimerandom", "min": 1, "max": 1]]
        )), seed: 11)
        system.advance(0.75, cursor: .zero, emitter: matrix_identity_float4x4)
        let alphaAtThreeQuarters = try #require(system.liveParticles.first?.alpha)
        // At t=0.75 the correct WPE ramp has completed one sixth of the
        // [0.7, 1.0] fade-out interval. The old `(1 - t) / fadeouttime`
        // formula would already be at about 0.25.
        #expect(abs(alphaAtThreeQuarters - (5.0 / 6.0)) < 0.08)
        system.advance(0.2, cursor: .zero, emitter: matrix_identity_float4x4)
        let alphaNearDeath = try #require(system.liveParticles.first?.alpha)
        #expect(alphaNearDeath < 0.18)
    }

    @Test func sphereEmitterSpeedIsRadialAndOutward() throws {
        var system = SceneParticleSystem(definition: try bag(baseParticleDefinition(
            emitterExtra: ["distancemin": 10, "distancemax": 10, "speedmin": 100, "speedmax": 100]
        )), seed: 3)
        system.advance(1.0 / 30.0, cursor: .zero, emitter: matrix_identity_float4x4)
        let particle = try #require(system.liveParticles.first)
        #expect(abs(simd_length(particle.p) - 10) < 0.01)
        #expect(abs(simd_length(particle.v) - 100) < 0.01)
        #expect(simd_dot(particle.p, particle.v) > 0)
    }

    @Test func boxDistanceMinIsPerAxisInnerExclusion() throws {
        var definition = baseParticleDefinition(emitterExtra: [
            "name": "boxrandom", "instantaneous": 32,
            "distancemin": "10 10 10", "distancemax": "20 20 20", "directions": "1 1 1"
        ])
        definition["maxcount"] = 32
        var system = SceneParticleSystem(definition: try bag(definition), seed: 7)
        system.advance(1.0 / 30.0, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(system.count == 32)
        for particle in system.liveParticles {
            for axis in 0..<3 {
                #expect(abs(particle.p[axis]) >= 9.99)
                #expect(abs(particle.p[axis]) <= 20.01)
            }
        }
    }

    @Test func rotationAndAngularVelocitySerializedValuesAreRadians() throws {
        var system = SceneParticleSystem(definition: try bag(baseParticleDefinition(
            operators: [["name": "angularmovement"]],
            initializers: [
                ["name": "rotationrandom", "min": "0 0 3.14159265", "max": "0 0 3.14159265"],
                ["name": "angularvelocityrandom", "min": "0 0 3.14159265", "max": "0 0 3.14159265"]
            ]
        )), seed: 5)
        system.advance(0.1, cursor: .zero, emitter: matrix_identity_float4x4)
        let rotation = try #require(system.liveParticles.first?.rotation.z)
        // Correct radians are >3.0 here; the former degrees conversion produced ~0.055.
        #expect(rotation > 3.0)
    }

    @Test func velocityDoesNotIntegrateWithoutMovementOperator() throws {
        var system = SceneParticleSystem(definition: try bag(baseParticleDefinition(
            initializers: [["name": "velocityrandom", "min": "100 0 0", "max": "100 0 0"]],
            emitterExtra: ["distancemin": 10, "distancemax": 10]
        )), seed: 13)
        system.advance(0.1, cursor: .zero, emitter: matrix_identity_float4x4)
        let initial = try #require(system.liveParticles.first?.p)
        system.advance(0.2, cursor: .zero, emitter: matrix_identity_float4x4)
        let later = try #require(system.liveParticles.first?.p)
        #expect(simd_distance(initial, later) < 0.001)
    }

    @Test func instanceOverrideScalesLifetimeSizeAndVelocity() throws {
        var system = SceneParticleSystem(definition: try bag(baseParticleDefinition(
            initializers: [
                ["name": "lifetimerandom", "min": 2, "max": 2],
                ["name": "sizerandom", "min": 4, "max": 4],
                ["name": "velocityrandom", "min": "10 0 0", "max": "10 0 0"]
            ]
        )), seed: 17)
        system.setInstanceOverride(["lifetime": .number(0.5), "size": .number(3), "speed": .number(2)], revision: 1)
        system.advance(1.0 / 30.0, cursor: .zero, emitter: matrix_identity_float4x4)
        let particle = try #require(system.liveParticles.first)
        #expect(abs(particle.lifetime - 1) < 0.001)
        #expect(abs(particle.size - 12) < 0.001)
        #expect(abs(particle.v.x - 20) < 0.001)
    }

    @Test func instanceCountControlsEmissionAndRateControlsSimulationTime() throws {
        var definition = baseParticleDefinition(
            operators: [["name": "movement"]],
            initializers: [
                ["name": "lifetimerandom", "min": 10, "max": 10],
                ["name": "velocityrandom", "min": "10 0 0", "max": "10 0 0"]
            ],
            emitterExtra: ["rate": 10, "instantaneous": 0]
        )
        definition["maxcount"] = 100
        var system = SceneParticleSystem(definition: try bag(definition), seed: 29)
        system.setInstanceOverride(["count": .number(2), "rate": .number(2)], revision: 1)
        system.advance(0.5, cursor: .zero, emitter: matrix_identity_float4x4)
        // Simulation time is 1 second after rate=2, while count=2 doubles emission:
        // 10/s * 2 count * 1 simulated second.
        #expect(system.count == 20)
        let x = try #require(system.liveParticles.first?.p.x)
        #expect(x > 8.5)
    }

    @Test func spriteTrailLengthCompensatesLayerScaleLikeRainPerspective() throws {
        var system = SceneParticleSystem(definition: try bag(baseParticleDefinition(
            initializers: [
                ["name": "velocityrandom", "min": "0 -3000 0", "max": "0 -3000 0"],
                ["name": "sizerandom", "min": 5, "max": 5],
                ["name": "lifetimerandom", "min": 1, "max": 1]
            ],
            renderer: ["name": "spritetrail", "length": 0.005, "minlength": 0, "maxlength": 100]
        )), seed: 19)
        system.advance(1.0 / 30.0, cursor: .zero, emitter: matrix_identity_float4x4)
        let world = scaling(SIMD3<Float>(0.1, 0.1, 1))
        let batches = system.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: try animatedWhite(), world: world)
        let vertices = try #require(batches.first?.vertices)
        let ys = vertices.map(\.position.y)
        let xes = vertices.map(\.position.x)
        // Ideal length is 3000 * 0.005 = 15 after transformation. In emitter-local
        // coordinates a 0.1 layer scale therefore needs a 150-unit quad, not 15 units.
        #expect((ys.max() ?? 0) - (ys.min() ?? 0) > 100)
        #expect((xes.max() ?? 0) - (xes.min() ?? 0) < 6)
    }

    @Test func ropeUsesConfiguredCatmullRomSubdivisionCount() throws {
        var definition = baseParticleDefinition(
            initializers: [["name": "lifetimerandom", "min": 10, "max": 10]],
            renderer: ["name": "rope", "subdivision": 3],
            emitterExtra: ["instantaneous": 3]
        )
        definition["maxcount"] = 3
        var system = SceneParticleSystem(definition: try bag(definition), seed: 23)
        system.advance(1.0 / 30.0, cursor: .zero, emitter: matrix_identity_float4x4)
        let batches = system.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: try animatedWhite())
        let vertices = try #require(batches.first?.vertices)
        // Two connected segments x three quads each x six vertices per quad.
        #expect(vertices.count == 36)
    }
    @Test func mapSequenceAroundControlPointPreservesEmitterRadius() throws {
        var definition = baseParticleDefinition(
            initializers: [["name": "mapsequencearoundcontrolpoint", "controlpoint": 0, "count": 4]],
            emitterExtra: ["instantaneous": 4, "distancemin": 10, "distancemax": 10]
        )
        definition["maxcount"] = 4
        var system = SceneParticleSystem(definition: try bag(definition), seed: 31)
        system.advance(1.0 / 30.0, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(system.count == 4)
        for particle in system.liveParticles {
            #expect(abs(hypot(particle.p.x, particle.p.y) - 10) < 0.01)
        }
    }

    @Test func disabledEventEmissionStopsNewParticlesButExistingParticlesFinishNaturally() throws {
        var definition = baseParticleDefinition(
            initializers: [["name": "lifetimerandom", "min": 0.5, "max": 0.5]],
            emitterExtra: ["rate": 100, "instantaneous": 0]
        )
        definition["maxcount"] = 64
        var system = SceneParticleSystem(definition: try bag(definition), seed: 37)
        system.advance(0.1, cursor: .zero, emitter: matrix_identity_float4x4)
        let initialCount = system.count
        #expect(initialCount > 0)
        system.emissionEnabled = false
        system.advance(0.1, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(system.count <= initialCount)
        system.advance(0.6, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(system.count == 0)
    }

    @Test func builtinParticleSpritesheetsAndOrganicTexturesParseCleanly() throws {
        let builtin = BuiltinAssetsProvider()
        for spritesheet in ["materials/particle/debris/debris1.tex", "materials/particle/nature/rosepetals.tex"] {
            let tex = try TexParser.parse(try builtin.readData(spritesheet))
            let anim = try #require(tex.animation)
            #expect(anim.frames.count == 8)
            #expect(anim.gifWidth == 64 && anim.gifHeight == 64)
        }
        for single in [
            "materials/particle/fog/fog1.tex",
            "materials/particle/fog/fog3.tex",
            "materials/particle/fire/fire1.tex",
            "materials/particle/beam/beam_1.tex",
            "materials/particle/drop.tex",
            "materials/particle/halo.tex",
            "materials/particle/halo_2.tex",
            "materials/particle/light/light_shafts_6.tex",
        ] {
            let tex = try TexParser.parse(try builtin.readData(single))
            #expect(tex.textureWidth >= 32 && tex.textureHeight >= 64)
        }
    }

    @Test func transparentAndDegenerateSpritesAreCulledFromBatches() throws {
        var zeroAlphaDef = baseParticleDefinition(
            initializers: [
                ["name": "alpharandom", "min": 0.0, "max": 0.0],
                ["name": "sizerandom", "min": 16, "max": 16],
            ],
            emitterExtra: ["instantaneous": 4]
        )
        zeroAlphaDef["maxcount"] = 4
        var zeroAlphaSystem = SceneParticleSystem(definition: try bag(zeroAlphaDef), seed: 41)
        zeroAlphaSystem.advance(1.0 / 60.0, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(zeroAlphaSystem.count == 4)
        #expect(zeroAlphaSystem.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: try animatedWhite()).isEmpty)

        var tinySizeDef = baseParticleDefinition(
            initializers: [
                ["name": "alpharandom", "min": 1.0, "max": 1.0],
                ["name": "sizerandom", "min": 0.005, "max": 0.005],
            ],
            emitterExtra: ["instantaneous": 4]
        )
        tinySizeDef["maxcount"] = 4
        var tinySizeSystem = SceneParticleSystem(definition: try bag(tinySizeDef), seed: 43)
        tinySizeSystem.advance(1.0 / 60.0, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(tinySizeSystem.count == 4)
        #expect(tinySizeSystem.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: try animatedWhite()).isEmpty)
    }

    @Test func perspectiveHighDensityParticleSystemRemainsExactAndBounded() throws {
        var def = baseParticleDefinition(
            operators: [
                ["name": "movement", "gravity": "0 0 0"],
                ["name": "oscillateposition", "frequencymin": 10, "frequencymax": 20, "scalemin": 5, "scalemax": 10, "mask": "75 75 25"],
            ],
            initializers: [
                ["name": "lifetimerandom", "min": 0.8, "max": 0.8],
                ["name": "sizerandom", "min": 75, "max": 100, "exponent": 30],
                ["name": "alpharandom", "min": 0.5, "max": 0.7],
                ["name": "velocityrandom", "min": "-500 -250 -500", "max": "500 -750 500"],
            ],
            emitterExtra: [
                "name": "sphererandom",
                "rate": 25000,
                "instantaneous": 500,
                "distancemin": 1,
                "distancemax": 2000,
                "directions": "1 1 0.3",
            ]
        )
        def["maxcount"] = 25000
        def["flags"] = 7 // worldspace | spritenoframeblending | perspective
        def["animationmode"] = "randomframe"

        var system = SceneParticleSystem(definition: try bag(def), seed: 45)
        let world = translation(SIMD3<Float>(960, 540, 0))
        let tex = try animatedWhite()
        for _ in 0..<60 {
            system.advance(1.0 / 60.0, cursor: .zero, emitter: world)
        }
        #expect(system.count > 15_000 && system.count <= 25_000)
        let batches = system.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: tex, world: world, canvasCenter: [960, 540])
        #expect(batches.count == 1)
        let verts = try #require(batches.first?.vertices)
        #expect(verts.count > 0 && verts.count % 6 == 0)
        for v in verts.prefix(120) {
            #expect(v.position.x.isFinite && v.position.y.isFinite && v.position.z.isFinite)
            #expect(v.color.w >= 0.49 && v.color.w <= 0.71)
        }
    }

}
