import Foundation
import ImageIO
import KabeAssets
import KabeCore
import KabeShader
import Metal
import Testing
@testable import KabeScene

@Suite(.serialized) @MainActor struct KabeSceneTests {
    typealias JSON = [String: Any]
    let w = 96, h = 64
    func data(_ json: Any) throws -> Data { try JSONSerialization.data(withJSONObject: json) }
    func wallpaper(_ objects: [JSON], general: JSON = [:], files: [String: Data] = [:]) throws -> CompositeVFS {
        var files = files
        var g: JSON = ["orthogonalprojection": ["width": w, "height": h]]
        g.merge(general) { _, new in new }
        files["scene.json"] = try data([
            "general": g, "camera": ["eye": "0 0 1", "center": "0 0 0", "up": "0 1 0"], "objects": objects
        ])
        files["project.json"] = try data(["title": "Metal fixture", "type": "scene", "file": "scene.json"])
        return CompositeVFS(mounts: [MemoryVFSMount(files: files)])
    }
    func headless(_ vfs: CompositeVFS) async throws -> HeadlessSceneRenderer {
        try await HeadlessSceneRenderer(vfs: vfs, width: w, height: h)
    }
    func pixels(_ r: HeadlessSceneRenderer, dt: Double = 0) throws -> Data {
        try r.render(deltaTime: dt); return r.readRGBA()
    }
    func rgb(_ d: Data, _ x: Int, _ y: Int) -> SIMD3<Int> {
        let i = ((h - 1 - y) * w + x) * 4
        return [Int(d[i]), Int(d[i + 1]), Int(d[i + 2])]
    }
    func weightedX(_ d: Data) -> Double {
        var total = 0.0, sum = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let weight = Double(rgb(d, x, y).x)
                sum += weight * Double(x); total += weight
            }
        }
        return sum / max(1, total)
    }

    @Test func imageEffectsBloomAndParallax() async throws {
        var pattern = Data()
        for y in 0..<8 {
            for x in 0..<8 {
                let c: UInt8 = (x + y).isMultiple(of: 2) ? 180 : 80
                pattern.append(contentsOf: [c, c, c, 255])
            }
        }
        let files = try [
            "models/card.json": data(["material": "materials/card.json", "width": 24, "height": 24]),
            "materials/card.json": data(["passes": [["shader": "genericimage2", "textures": ["card"]]]]),
            "materials/card.tex": TexWriter.write(
                format: .rgba8888, images: [[.init(width: 8, height: 8, data: pattern)]],
                flags: [.clampUVs, .noInterpolation])
        ]
        let objects: [JSON] = [
            ["id": 1, "image": "util/white", "size": "96 64", "origin": "48 32 0", "color": "0 0 0.08"],
            [
                "id": 2, "image": "models/card.json", "origin": "40 32 0", "parallaxDepth": "0.5 0",
                "effects": [
                    [
                        "file": "effects/waterwaves/effect.json", "visible": ["value": false, "user": "wave"],
                        "passes": [["constantshadervalues": ["strength": 3]]]
                    ],
                    [
                        "file": "effects/tint/effect.json", "visible": ["value": false, "user": "tint"],
                        "passes": [["constantshadervalues": ["strength": 1, "color": "1 0 0"]]]
                    ]
                ]
            ]
        ]
        let r = try await headless(
            wallpaper(
                objects,
                general: [
                    "bloom": ["value": false, "user": "bloom"], "bloomthreshold": 0.12,
                    "bloomstrength": 1.5, "cameraparallax": true, "cameraparallaxamount": 1,
                    "cameraparallaxdelay": 0, "cameraparallaxmouseinfluence": 1
                ], files: files))
        let original = try pixels(r)
        #expect(rgb(original, 39, 32).y > 60)
        r.renderer.updateUserProperties(["wave": .bool(true)])
        let warped = try pixels(r)
        #expect(warped != original)
        r.renderer.updateUserProperties(["tint": .bool(true)])
        let tinted = try pixels(r)
        #expect(rgb(tinted, 40, 32).y == 0 && rgb(tinted, 40, 32).x > 60)
        r.renderer.updateUserProperties(["bloom": .bool(true)])
        let bloom = try pixels(r)
        #expect(rgb(bloom, 55, 32).x > rgb(tinted, 55, 32).x)
        r.renderer.updatePointer(normalized: [0.75, 0.5], leftDown: false)
        let shifted = try pixels(r)
        #expect(weightedX(shifted) - weightedX(bloom) > 8)
        #expect(rgb(shifted, 2, 2).z > 10)
    }

    @Test func cursorEmitterVelocityGravityAndFadeReachPixels() async throws {
        let definition: JSON = [
            "maxcount": 16, "material": "materials/dot.json",
            "emitter": [
                [
                    "name": "sphererandom", "rate": 0, "instantaneous": 3, "directions": "1 1 0",
                    "distancemin": 0, "distancemax": 1, "controlpoint": 0
                ]
            ],
            "initializer": [
                ["name": "velocityrandom", "min": "24 0 0", "max": "24 0 0"],
                ["name": "lifetimerandom", "min": 1.0, "max": 1.0], ["name": "sizerandom", "min": 4, "max": 4]
            ],
            "operator": [["name": "movement", "gravity": "0 -20 0", "drag": 0], ["name": "alphafade", "fadeouttime": 1]],
            "renderer": [["name": "sprite"]], "controlpoint": [["id": 0, "locktocursor": true]]
        ]
        let r = try await headless(
            wallpaper(
                [["id": 9, "particle": "particles/dot.json", "origin": "8 4 0"]],
                files: [
                    "particles/dot.json": data(definition),
                    "materials/dot.json": data(["passes": [["shader": "genericparticle"]]])
                ]))
        r.renderer.updatePointer(normalized: [0.25, 0.5], leftDown: true)
        let initial = try pixels(r)
        #expect(r.renderer.particleCount(layerID: 9) == 3)
        #expect(rgb(initial, 24, 32).x > 230)
        let moved = try pixels(r, dt: 0.75)
        #expect(weightedX(moved) - weightedX(initial) > 16)
        #expect(rgb(moved, 42, 26).x > 10 && rgb(moved, 42, 26).x < 200)
        let ended = try pixels(r, dt: 0.3)
        #expect(r.renderer.particleCount(layerID: 9) == 0)
        #expect(rgb(ended, 42, 26) == .zero)
    }

    @Test func puppetSidecarsDeformOnlyWeightedVertices() async throws {
        let vertices = [
            MdlVertex(position: [0, 0, 0], boneWeights: [1, 0, 0, 0]),
            MdlVertex(position: [18, 0, 0], boneWeights: [1, 0, 0, 0]),
            MdlVertex(position: [0, 12, 0], boneIndices: [1, 0, 0, 0], boneWeights: [1, 0, 0, 0])
        ]
        let mesh = MdlMesh(
            materialPaths: ["materials/paper.json"], vertexFormat: 0x180000B, vertices: vertices, indices: [0, 1, 2])
        let skeleton = try MdlSkeleton(bones: [.init(name: "root"), .init(name: "tip", parentIndex: 0)])
        let clip = try MdlAnimation(
            id: 1, name: "stretch", mode: .single, fps: 1, frameCount: 2,
            tracks: [[.init()], [.init(), .init(position: [0, 20, 0])]])
        let files = try [
            "models/paper.mdl": MdlWriter.write(.init(meshes: [mesh])),
            "models/paper.mdls": MdlWriter.writeSkeleton(skeleton), "models/paper.mdla": MdlWriter.writeAnimations([clip]),
            "materials/paper.json": data(["passes": [["shader": "genericimage2", "textures": ["util/white"]]]])
        ]
        let r = try await headless(
            wallpaper(
                [
                    [
                        "id": 1, "image": "models/paper.mdl", "origin": "20 10 0",
                        "animationlayers": [["name": "stretch", "rate": 1, "animation": 1]]
                    ]
                ], files: files))
        let rest = try pixels(r), deformed = try pixels(r, dt: 1)
        #expect(rgb(rest, 23, 14).x == 255 && rgb(deformed, 23, 14).x == 255)
        #expect(rgb(rest, 22, 31).x == 0 && rgb(deformed, 22, 31).x == 255)
        #expect(rgb(deformed, 40, 10).x == 0)
    }

    @Test func scriptTextUserPropertiesPNGAndTimings() async throws {
        let objects: [JSON] = [
            [
                "id": 1, "name": "card", "image": "util/white", "size": "8 8",
                "origin": [
                    "value": "12 10 0",
                    "script": "export function update(v){ return v.add(new Vec3(engine.frametime * 16,0,0)); }"
                ],
                "alpha": ["value": 1, "script": "export function update(v){return engine.userProperties.opacity;}"]
            ],
            [
                "id": 2, "name": "caption", "text": ["user": "label", "value": "I"], "pointsize": 20, "size": "64 28",
                "origin": "48 45 0",
                "horizontalalign": "left", "verticalalign": "top", "shadow": true
            ]
        ]
        let r = try await headless(wallpaper(objects))
        r.renderer.updateUserProperties(["opacity": .number(1)])
        let initial = try pixels(r)
        #expect(rgb(initial, 12, 10).x == 255)
        let stable = try pixels(r)
        #expect(stable == initial)
        #expect(r.renderer.texts[2]?.rasterizations == 1)
        r.renderer.updateUserProperties(["label": .string("Hello"), "opacity": .number(0.5)])
        let next = try pixels(r, dt: 1)
        #expect(rgb(next, 12, 10).x == 0 && (126...129).contains(rgb(next, 28, 10).x))
        var changedGlyphs = 0
        for y in 33..<59 { for x in 0..<w where rgb(next, x, y) != rgb(initial, x, y) { changedGlyphs += 1 } }
        #expect(changedGlyphs > 80)
        #expect(r.renderer.texts[2]?.rasterizations == 2)
        let benchmark = try r.render(frames: 4)
        #expect(benchmark.frames.count == 4)
        #expect(benchmark.frames.allSatisfy { $0.cpuMilliseconds > 0 && $0.gpuMilliseconds > 0 && $0.wallMilliseconds > 0 })
        let png = try r.pngData()
        let imageSource = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        #expect(image.width == w && image.height == h)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        try r.writePNG(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == png)
        print(
            "Scene fixture, \(benchmark.deviceName), \(benchmark.frames.count) frames: CPU \(benchmark.averageCPUMilliseconds) ms, GPU \(benchmark.averageGPUMilliseconds) ms"
        )
    }
}
