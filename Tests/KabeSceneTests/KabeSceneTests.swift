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
        #expect(weightedX(shifted) - weightedX(bloom) < -8)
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
            "operator": [["name": "movement", "gravity": "0 -20 0", "drag": 0], ["name": "alphafade", "fadeintime": 0, "fadeouttime": 0.25]],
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
        let moved = try pixels(r, dt: 0.8)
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

    @Test func layerHitTestingTriggersEnterLeaveDownUpClickAndUpdatesPixels() async throws {
        let bgScript = """
        'use strict';
        let clicked = false;
        export function cursorEnter() { if (!clicked) { thisLayer.color = new Vec3(0, 0, 1); } }
        export function cursorLeave() { if (!clicked) { thisLayer.color = new Vec3(1, 0, 0); } }
        export function cursorDown() { clicked = false; thisLayer.color = new Vec3(1, 1, 0); }
        export function cursorUp() { thisLayer.color = new Vec3(1, 0, 1); }
        export function cursorClick() { clicked = true; thisLayer.color = new Vec3(0, 1, 0); }
        export function update(v) { return v; }
        """
        let topButtonScript = """
        'use strict';
        export function cursorClick() { thisLayer.visible = false; }
        export function update(v) { return v; }
        """
        let rotatedScript = """
        'use strict';
        export function cursorClick() { thisLayer.color = new Vec3(0, 1, 0); }
        export function update(v) { return v; }
        """
        let objects: [JSON] = [
            [
                "id": 1, "name": "bgCard", "image": "util/white", "size": "40 32", "origin": "32 32 0",
                "color": ["value": "1 0 0", "script": bgScript]
            ],
            [
                "id": 2, "name": "topButton", "image": "util/white", "size": "16 16", "origin": "44 32 0",
                "color": "0.5 0.5 0.5",
                "visible": ["value": true, "script": topButtonScript]
            ],
            [
                "id": 3, "name": "rotatedButton", "image": "util/white", "size": "24 8", "origin": "76 32 0",
                "angles": "0 0 1.5707963",
                "color": ["value": "0 0 1", "script": rotatedScript]
            ],
            [
                // Transparent non-interactive top overlay must not block hit-testing underneath.
                "id": 4, "name": "overlay", "image": "util/white", "size": "96 64", "origin": "48 32 0", "alpha": 0
            ]
        ]

        let r = try await headless(wallpaper(objects))
        let initial = try pixels(r)
        #expect(rgb(initial, 20, 32) == [255, 0, 0])
        #expect(rgb(initial, 44, 32).x > 120 && rgb(initial, 44, 32).x < 135)
        #expect(rgb(initial, 76, 40) == [0, 0, 255])

        // 1. Hover into bgCard (non-overlapping region): cursorEnter -> blue.
        r.renderer.updatePointer(normalized: [20 / Float(w), 32 / Float(h)], leftDown: false)
        let enteredBg = try pixels(r)
        #expect(rgb(enteredBg, 20, 32) == [0, 0, 255])

        // 2. Move into overlapping topButton: cursorLeave fires on bgCard (returns red) and hover switches to topButton.
        r.renderer.updatePointer(normalized: [44 / Float(w), 32 / Float(h)], leftDown: false)
        let enteredTop = try pixels(r)
        #expect(rgb(enteredTop, 20, 32) == [255, 0, 0])

        // 3. Click topButton -> cursorDown + cursorUp + cursorClick hides topButton and uncovers bgCard beneath.
        r.renderer.updatePointer(normalized: [44 / Float(w), 32 / Float(h)], leftDown: true)
        _ = try pixels(r)
        r.renderer.updatePointer(normalized: [44 / Float(w), 32 / Float(h)], leftDown: false)
        let afterHideTop = try pixels(r)
        #expect(rgb(afterHideTop, 44, 32) == [255, 0, 0])

        // 4. Press & drag OFF bgCard to empty area before release -> cursorUp (magenta) runs WITHOUT cursorClick (not green).
        r.renderer.updatePointer(normalized: [20 / Float(w), 32 / Float(h)], leftDown: true)
        let pressedBg = try pixels(r)
        #expect(rgb(pressedBg, 20, 32) == [255, 255, 0])

        r.renderer.updatePointer(normalized: [5 / Float(w), 5 / Float(h)], leftDown: true)
        _ = try pixels(r)
        r.renderer.updatePointer(normalized: [5 / Float(w), 5 / Float(h)], leftDown: false)
        let releasedOff = try pixels(r)
        #expect(rgb(releasedOff, 20, 32) == [255, 0, 255])

        // 5. Press & release inside bgCard triggers cursorClick -> turns green.
        r.renderer.updatePointer(normalized: [20 / Float(w), 32 / Float(h)], leftDown: true)
        _ = try pixels(r)
        r.renderer.updatePointer(normalized: [20 / Float(w), 32 / Float(h)], leftDown: false)
        let clickedBg = try pixels(r)
        #expect(rgb(clickedBg, 20, 32) == [0, 255, 0])

        // 6. Rotated layer (24x8 rotated 90deg -> 8x24 around (76,32)): click at (84,32) misses, (76,40) hits!
        r.renderer.updatePointer(normalized: [84 / Float(w), 32 / Float(h)], leftDown: true)
        _ = try pixels(r)
        r.renderer.updatePointer(normalized: [84 / Float(w), 32 / Float(h)], leftDown: false)
        let missedRotated = try pixels(r)
        #expect(rgb(missedRotated, 76, 40) == [0, 0, 255])

        r.renderer.updatePointer(normalized: [76 / Float(w), 40 / Float(h)], leftDown: true)
        _ = try pixels(r)
        r.renderer.updatePointer(normalized: [76 / Float(w), 40 / Float(h)], leftDown: false)
        let clickedRotated = try pixels(r)
        #expect(rgb(clickedRotated, 76, 40) == [0, 255, 0])
    }

    @Test func propertyKeyframeCurvesDriveAlphaAndOriginInSingleLoopAndMirrorModes() async throws {
        let objects: [JSON] = [
            [
                "id": 1, "name": "fadeSingle", "image": "util/white", "size": "12 12", "origin": "16 32 0", "color": "1 1 1",
                "alpha": [
                    "value": 1.0,
                    "animation": [
                        "c0": [
                            ["frame": 0, "value": 0.0, "front": ["x": 20, "y": 0]],
                            ["frame": 60, "value": 1.0, "back": ["x": -20, "y": 0]]
                        ],
                        "options": ["fps": 60, "length": 60, "mode": "single"]
                    ]
                ]
            ],
            [
                "id": 2, "name": "orbitLoop", "image": "util/white", "size": "8 8", "color": "1 0 0",
                "origin": [
                    "value": "36 16 0",
                    "animation": [
                        "c0": [["frame": 0, "value": 36], ["frame": 60, "value": 60]],
                        "c1": [["frame": 0, "value": 16], ["frame": 60, "value": 40]],
                        "options": ["fps": 60, "length": 60, "mode": "loop"]
                    ]
                ]
            ],
            [
                "id": 3, "name": "shuttleMirror", "image": "util/white", "size": "8 8", "color": "0 1 0",
                "origin": [
                    "value": "16 52 0",
                    "animation": [
                        "c0": [["frame": 0, "value": 16], ["frame": 60, "value": 80]],
                        "options": ["fps": 60, "length": 60, "mode": "mirror"]
                    ]
                ]
            ]
        ]

        let r = try await headless(wallpaper(objects))

        // t = 0.0s: fadeSingle alpha = 0 (black), orbitLoop at (36, 16), shuttleMirror at (16, 52)
        let f0 = try pixels(r, dt: 0)
        #expect(rgb(f0, 16, 32) == [0, 0, 0])
        #expect(rgb(f0, 36, 16) == [255, 0, 0])
        #expect(rgb(f0, 16, 52) == [0, 255, 0])

        // t = 0.25s (frame 15): Bezier ease-in curve gives 0.15625 (~40/255, strictly below linear 0.25 = 64).
        let fQuarter = try pixels(r, dt: 0.25)
        let fadeQ = rgb(fQuarter, 16, 32).x
        #expect(fadeQ > 25 && fadeQ < 55)
        #expect(rgb(fQuarter, 42, 22) == [255, 0, 0])

        // t = 0.50s (frame 30): orbitLoop at (48, 28), shuttleMirror at (48, 52).
        let fHalf = try pixels(r, dt: 0.25)
        #expect(rgb(fHalf, 48, 28) == [255, 0, 0])
        #expect(rgb(fHalf, 36, 16) == [0, 0, 0])
        #expect(rgb(fHalf, 48, 52) == [0, 255, 0])

        // t = 1.00s (frame 60): single = 1.0 (white), loop wraps back to (36, 16), mirror hits peak (80, 52).
        let fOne = try pixels(r, dt: 0.5)
        #expect(rgb(fOne, 16, 32) == [255, 255, 255])
        #expect(rgb(fOne, 36, 16) == [255, 0, 0])
        #expect(rgb(fOne, 48, 28) == [0, 0, 0])
        #expect(rgb(fOne, 80, 52) == [0, 255, 0])
        #expect(rgb(fOne, 48, 52) == [0, 0, 0])

        // t = 1.50s (frame 90): single stays held at 1.0 (white), mirror reverses back to (48, 52).
        let fOneHalf = try pixels(r, dt: 0.5)
        #expect(rgb(fOneHalf, 16, 32) == [255, 255, 255])
        #expect(rgb(fOneHalf, 48, 28) == [255, 0, 0])
        #expect(rgb(fOneHalf, 48, 52) == [0, 255, 0])
        #expect(rgb(fOneHalf, 80, 52) == [0, 0, 0])
    }
}
