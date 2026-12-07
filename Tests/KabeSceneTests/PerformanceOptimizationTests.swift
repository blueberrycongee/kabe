import Foundation
import KabeAssets
import KabeShader
import Metal
import simd
import Testing
@testable import KabeScene

@Suite(.serialized) @MainActor struct PerformanceOptimizationTests {
    @Test func cappedTextureUploadKeepsLogicalResolutionAndUVConsistent() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var base = Data()
        for i in 0..<(8 * 4) { base.append(contentsOf: [UInt8(i), 20, 40, 255]) }
        let mips = [base, Data(repeating: 30, count: 4 * 2 * 4), Data(repeating: 40, count: 2 * 1 * 4)].enumerated().map {
            TexMipmap(width: 8 >> $0.offset, height: 4 >> $0.offset, data: $0.element)
        }
        let data = try TexWriter.write(format: .rgba8888, images: [mips], imageSize: [6, 4])
        let tex = try TexParser.parse(data)
        let exact = try TexMetalUploader.upload(tex, device: device)
        #expect(exact.width == 8 && exact.height == 4 && exact.mipmapLevelCount == 3)
        let scaled = try TexMetalUploader.upload(tex, device: device, maxDimension: 4)
        #expect(scaled.width == 4 && scaled.height == 2 && scaled.mipmapLevelCount == 3)
        var scene = SceneTexture(scaled)
        scene.logicalSize = [6, 4]
        let logical = SIMD2<Float>(6, 4) * SIMD2<Float>(4, 2) / SIMD2<Float>(8, 4)
        scene.resolutionLogicalSize = logical
        scene.uv.columns.0.x = logical.x / 4
        scene.uv.columns.1.y = logical.y / 2
        #expect(scene.resolution == [4, 2, 3, 2])
        #expect(scene.uv.columns.0.x == 0.75 && scene.uv.columns.1.y == 1)
    }

    @Test func analyticalCurlIsFiniteSmoothAndDivergenceFree() {
        let p = SIMD3<Float>(0.37, -1.2, 4.8)
        let a = wpeCurlNoise(p), b = wpeCurlNoise(p + SIMD3<Float>(repeating: 0.001))
        #expect(a.x.isFinite && a.y.isFinite && a.z.isFinite)
        #expect(simd_length(a - b) < 0.1)
        let e = Float(0.002)
        let dx = (wpeCurlNoise(p + SIMD3(e, 0, 0)) - wpeCurlNoise(p - SIMD3(e, 0, 0))) / (2 * e)
        let dy = (wpeCurlNoise(p + SIMD3(0, e, 0)) - wpeCurlNoise(p - SIMD3(0, e, 0))) / (2 * e)
        let dz = (wpeCurlNoise(p + SIMD3(0, 0, e)) - wpeCurlNoise(p - SIMD3(0, 0, e))) / (2 * e)
        #expect(abs(dx.x + dy.y + dz.z) < 0.01)
    }

    @Test func largeParticleVertexBatchUsesArenaAndStillDraws() async throws {
        let scene = KabeSceneTests()
        let definition: [String: Any] = [
            "maxcount": 100, "material": "materials/dot.json",
            "emitter": [[
                "name": "sphererandom", "rate": 0, "instantaneous": 90,
                "distancemin": 2, "distancemax": 42, "directions": "1 1 0"
            ]],
            "initializer": [
                ["name": "lifetimerandom", "min": 2.0, "max": 2.0],
                ["name": "sizerandom", "min": 2, "max": 2]
            ],
            "operator": [["name": "movement"]], "renderer": [["name": "sprite"]]
        ]
        let r = try await scene.headless(scene.wallpaper(
            [["id": 7, "particle": "particles/many.json", "origin": "48 32 0"]],
            files: [
                "particles/many.json": scene.data(definition),
                "materials/dot.json": scene.data(["passes": [["shader": "genericparticle"]]])
            ]))
        let pixels = try scene.pixels(r)
        #expect(r.renderer.particleCount(layerID: 7) == 90)
        #expect(pixels.contains { $0 > 0 })
    }
}
