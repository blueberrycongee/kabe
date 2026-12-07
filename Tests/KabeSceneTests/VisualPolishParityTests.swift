import Foundation
import KabeCore
import KabeShader
import Metal
import Testing
@testable import KabeScene
import simd

@Suite(.serialized) struct VisualPolishParityTests {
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

    private func trailSystem(flags: Int = 0) throws -> SceneParticleSystem {
        try SceneParticleSystem(definition: bag([
            "flags": flags,
            "material": "particle/halo_2",
            "emitter": [[
                "name": "volume sphere", "rate": 30, "maxcount": 8, "starttime": 1, "origin": "0 0 -768", "distancemin": 0, "distancemax": 0,
                "instantaneous": 1, "id": 0, "flags": 0
            ]],
            "initializer": [
                ["name": "velocityrandom", "min": "0 120 0", "max": "0 120 0"],
                ["name": "sizerandom", "min": 100, "max": 100],
                ["name": "lifetimerandom", "min": 4, "max": 4]
            ],
            "renderer": [[
                "name": "spritetrail", "length": 0.001, "maxlength": 10, "minlength": 0
            ]]
        ]), seed: 31)
    }

    @Test func spriteTrailDoesNotCompressBelowParticleDiameter() throws {
        var system = try trailSystem()
        system.advance(1.0 / 60.0, cursor: .zero, emitter: matrix_identity_float4x4)
        #expect(system.count > 0)
        let batches = try system.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: animatedWhite())
        let vertices = try #require(batches.first?.vertices)
        #expect(vertices.count >= 6)
        let firstParticle = Array(vertices.prefix(6)).map(\.position)
        let width = (firstParticle.map(\.x).max() ?? 0) - (firstParticle.map(\.x).min() ?? 0)
        let length = (firstParticle.map(\.y).max() ?? 0) - (firstParticle.map(\.y).min() ?? 0)
        #expect(width >= 99)
        #expect(length >= 99)
    }

    @Test func perspectiveParticlesAreProjectedTowardTheOrthographicCanvasCenter() throws {
        var system = try trailSystem(flags: 4)
        let world = translation([-533.195, 561.825, 0]) * scaling([0.138, -0.143, 1])
        system.advance(1.0 / 60.0, cursor: .zero, emitter: world)
        #expect(system.count > 0)
        let batches = try system.batches(right: [1, 0, 0], up: [0, 1, 0], sequence: animatedWhite(), world: world)
        let vertices = batches.first?.vertices ?? []
        #expect(!vertices.isEmpty)
        let scenePositions = vertices.map { world * SIMD4($0.position, 1) }
        let insideLeftWindow = scenePositions.contains { p in
            p.x >= 0 && p.x <= 350 && p.y >= 0 && p.y <= 1080
        }
        #expect(insideLeftWindow)
    }

    @Test func namedSingleKeyframeAnimationHoldsAuthoredBaseValueUntilStarted() throws {
        let documentData = try JSONSerialization.data(withJSONObject: [
            "general": [:],
            "objects": [[
                "id": 228,
                "type": "text",
                "text": "00:00:00",
                "origin": [
                    "value": "520 250 0",
                    "animation": [
                        "c1": [["frame": 0, "value": 0], ["frame": 90, "value": -110]],
                        "options": ["fps": 60, "length": 120, "mode": "single", "name": "Clock Up"]
                    ]
                ]
            ]]
        ])
        let bridge = try SceneScriptBridge(SceneDocument(data: documentData), users: [:])
        let layer = bridge.layers[0]
        try bridge.bindScene(vfs: CompositeVFS())
        bridge.tick(1.5)
        #expect(layer.origin.y == 250)
    }
}
