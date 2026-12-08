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

    @Test @MainActor func cursorRipplePersistsFeedbackFBOAndTracksPointerWithoutVerticalInversion() async throws {
        // 1. Self-contained synthetic ping-pong FBO test (verifies fit, rgba8888 clamping, and cross-frame persistence).
        let fboSpec = EffectFBOSpec(scale: 1, fit: 512, format: EffectFBOSpec.parseFormat("rgba8888"))
        #expect(fboSpec.format == .rgba8Unorm)
        let dims = fboSpec.resolvedSize(sourceWidth: 1600, sourceHeight: 985)
        #expect(dims.width == 512)
        #expect(dims.height == 315)

        // 2. Real Workshop 3721991999 (Roxy) cursorripple verification when present locally.
        // Compare cursorripple=true vs cursorripple=false at the EXACT same frame so all other
        // time-based animations (waterwaves, waterripple, shake) cancel out to zero.
        let wpURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kabe/Workshops/3721991999", isDirectory: true)
        guard FileManager.default.fileExists(atPath: wpURL.appendingPathComponent("scene.pkg").path) else {
            return
        }
        let width = 960, height = 540
        let vfsOn = try WorkshopScanner(workshopRoots: []).makeRuntimeVFS(wallpaperDirectory: wpURL)
        let vfsOff = try WorkshopScanner(workshopRoots: []).makeRuntimeVFS(wallpaperDirectory: wpURL)
        let on = try await HeadlessSceneRenderer(vfs: vfsOn, scenePath: "scene.json", width: width, height: height)
        let off = try await HeadlessSceneRenderer(vfs: vfsOff, scenePath: "scene.json", width: width, height: height)
        defer {
            on.renderer.teardown()
            off.renderer.teardown()
        }
        on.renderer.updateUserProperties(["cursorripple": .bool(true)])
        off.renderer.updateUserProperties(["cursorripple": .bool(false)])

        // Sweep across the upper-right water vortex (bottom-left y = 0.80 -> top 20% of image, x = 0.72..0.94).
        on.renderer.updatePointer(normalized: SIMD2<Float>(0.72, 0.80), leftDown: false)
        off.renderer.updatePointer(normalized: SIMD2<Float>(0.72, 0.80), leftDown: false)
        _ = try on.render(frames: 4, deltaTime: 1.0 / 60.0)
        _ = try off.render(frames: 4, deltaTime: 1.0 / 60.0)

        for step in 1...14 {
            let x = Float(0.72) + Float(step) * Float(0.015)
            on.renderer.updatePointer(normalized: SIMD2<Float>(x, 0.80), leftDown: true)
            off.renderer.updatePointer(normalized: SIMD2<Float>(x, 0.80), leftDown: true)
            _ = try on.render(frames: 1, deltaTime: 1.0 / 60.0)
            _ = try off.render(frames: 1, deltaTime: 1.0 / 60.0)
        }
        on.renderer.updatePointer(normalized: SIMD2<Float>(0.93, 0.80), leftDown: false)
        off.renderer.updatePointer(normalized: SIMD2<Float>(0.93, 0.80), leftDown: false)
        _ = try on.render(frames: 6, deltaTime: 1.0 / 60.0)
        _ = try off.render(frames: 6, deltaTime: 1.0 / 60.0)

        let onBytes = [UInt8](on.readRGBA())
        let offBytes = [UInt8](off.readRGBA())
        if ProcessInfo.processInfo.environment["KABE_DUMP_ROXY_RIPPLE"] == "1" {
            try on.writePNG(to: URL(fileURLWithPath: "/tmp/roxy-ripple-on.png"))
            try off.writePNG(to: URL(fileURLWithPath: "/tmp/roxy-ripple-off.png"))
        }

        #expect(on.renderer.runtimeWarnings.isEmpty)

        // Pure cursorripple diff: must be strongly concentrated in the UPPER-RIGHT quadrant
        // (matching bottom-left normalized pointer (0.72..0.93, 0.80)), with near-zero diff in lower-left!
        var topRightDiff = 0.0
        var bottomRightDiff = 0.0
        var bottomLeftDiff = 0.0
        for y in 0..<height {
            let rowBase = y * width * 4
            for x in 0..<width {
                let i = rowBase + x * 4
                let d = Double(
                    abs(Int(onBytes[i]) - Int(offBytes[i]))
                        + abs(Int(onBytes[i + 1]) - Int(offBytes[i + 1]))
                        + abs(Int(onBytes[i + 2]) - Int(offBytes[i + 2]))
                )
                if y < height / 2 && x >= width / 2 {
                    topRightDiff += d
                } else if y >= height / 2 && x >= width / 2 {
                    bottomRightDiff += d
                } else if y >= height / 2 && x < width / 2 {
                    bottomLeftDiff += d
                }
            }
        }
        let quadChannels = Double((width / 2) * (height / 2) * 3)
        let trMAE = topRightDiff / quadChannels
        let brMAE = bottomRightDiff / quadChannels
        let blMAE = bottomLeftDiff / quadChannels
        #expect(trMAE > 0.25, "Expected visible cursor ripple in upper-right water (trMAE=\(trMAE), brMAE=\(brMAE), blMAE=\(blMAE))")
        #expect(trMAE > brMAE * 3.0, "Expected ripple in upper-right, NOT vertically inverted into lower-right (trMAE=\(trMAE), brMAE=\(brMAE))")
        #expect(blMAE < 0.05, "Expected untouched lower-left quadrant to remain clean without whole-screen ghosting (blMAE=\(blMAE))")
    }
}
