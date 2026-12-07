import Foundation
import KabeAssets
import KabeCore
import KabeShader
import Testing
@testable import KabeScene

extension KabeSceneTests {
    @Test func nestedCompositionAndStraightAlphaBlendModes() async throws {
        let doc = try wallpaper([
            ["id": 1, "image": "util/white", "origin": "48 32 0", "size": "96 64", "color": "0.6 0.6 0.6"],
            [
                "id": 2, "composition": true, "origin": "20 32 0", "alpha": 0.5,
                "colorBlendMode": ["value": "normal", "user": "mode"],
                "children": [
                    ["id": 3, "image": "util/white", "size": "12 12", "color": "0.4 0.4 0.4"],
                    ["id": 4, "image": "util/white", "size": "8 8", "color": "0.4 0.4 0.4"]
                ]
            ]
        ])
        let r = try await headless(doc)
        let modes = [
            "normal": 0.4, "translucent": 0.4, "additive": 1, "multiply": 0.24, "screen": 0.76,
            "overlay": 0.52, "darken": 0.4, "lighten": 0.6, "subtract": 0.2
        ]
        for (mode, value) in modes {
            r.renderer.updateUserProperties(["mode": .string(mode)])
            let d = try pixels(r)
            #expect(abs(Double(rgb(d, 20, 32).x) / 255 - (0.6 + value) * 0.5) < 0.007, "\(mode)")
            #expect(rgb(d, 20, 32) == rgb(d, 15, 32))  // The group alpha is applied once, not per child.
            #expect(abs(rgb(d, 40, 32).x - 153) <= 1)
        }
    }

    @Test func customShaderReadsSlot15AudioArraysMatricesAndCombo() async throws {
        let fragment = """
            // [COMBO] {"combo":"ENABLED","default":1}
            uniform sampler2D g_Texture15; uniform vec2 taps[2]; uniform mat2 basis;
            varying vec2 uv;
            void main(){
            #if ENABLED
                vec3 c=vec3(g_AudioSpectrum16Right[15]+taps[1].y,g_AudioSpectrum32Left[31]+mul(basis,vec2(0,1)).x,
                            g_AudioSpectrum64Right[63]+g_Screen.x/384.0);
                gl_FragColor=vec4(c*texSample2D(g_Texture15,uv).rgb,1.0);
            #else
                gl_FragColor=vec4(0,0,0,1);
            #endif
            }
            """
        var slots = [Any](repeating: NSNull(), count: 16); slots[15] = "util/white"
        let material: JSON = [
            "passes": [
                [
                    "shader": "probe", "textures": slots, "combos": ["ENABLED": ["value": 1, "user": "enable"]],
                    "constantshadervalues": ["taps": [[0, 0], [0, 0.25]], "basis": "0 0.125 0 0"]
                ]
            ]
        ]
        let r = try await headless(
            wallpaper(
                [["id": 1, "fullscreen": true, "material": "materials/probe.json"]],
                files: [
                    "materials/probe.json": data(material), "shaders/probe.frag": Data(fragment.utf8),
                    "shaders/probe.vert": Data(
                        """
                        attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 uv;
                        void main(){gl_Position=vec4(a_Position,1);uv=a_TexCoord;}
                        """.utf8)
                ]))
        var audio = AudioSpectrumSnapshot.silent
        audio.right16[15] = 0.25; audio.left32[31] = 0.125; audio.right64[63] = 0.625
        r.renderer.updateAudioSpectrum(audio); r.renderer.setResolutionScale(0.5)
        let lit = try pixels(r)
        #expect(abs(rgb(lit, 48, 32).x - 128) <= 1 && abs(rgb(lit, 48, 32).y - 64) <= 1 && abs(rgb(lit, 48, 32).z - 191) <= 1)
        r.renderer.updateUserProperties(["enable": .number(0)])
        #expect(try rgb(pixels(r), 48, 32) == .zero)
    }

    @Test func namedEffectTargetsAndPrioritizedProjectAssets() async throws {
        let manifest: JSON = [
            "fbos": [["name": "tinted", "scale": 2]],
            "passes": [
                ["material": "materials/effects/tint.json", "target": "tinted"],
                ["shader": "passthrough", "bind": [["index": 0, "name": "original"]]],
                ["material": "materials/effects/blend.json", "bind": [["index": 1, "name": "tinted"]]]
            ]
        ]
        let r = try await headless(
            wallpaper(
                [
                    [
                        "image": "util/white", "origin": "48 32 0", "size": "12 12",
                        "effects": [
                            [
                                "file": "effects/custom/effect.json",
                                "passes": [
                                    ["constantshadervalues": ["strength": 1, "color": "0 1 0"]], [:],
                                    ["constantshadervalues": ["strength": 0.5]]
                                ]
                            ]
                        ]
                    ]
                ],
                files: ["effects/custom/effect.json": data(manifest)]))
        let d = try pixels(r)
        #expect(abs(rgb(d, 48, 32).x - 128) <= 1 && rgb(d, 48, 32).y == 255)
        #expect(rgb(d, 35, 32) == .zero)
    }

    @Test func variableDurationSpriteFramesFromDirectoryPackage() async throws {
        let redGreen = TexMipmap(width: 2, height: 1, data: Data([255, 0, 0, 255, 0, 255, 0, 255]))
        let frames = [
            TexFrame(imageId: 0, frameTime: 0.125, origin: .zero, widthAxis: [1, 0], heightAxis: [0, 1], atlasSize: [2, 1]),
            TexFrame(
                imageId: 0, frameTime: 0.375, origin: [1, 0], widthAxis: [1, 0], heightAxis: [0, 1], atlasSize: [2, 1])
        ]
        let tex = try TexWriter.write(
            format: .rgba8888, images: [[redGreen]], flags: [.noInterpolation],
            animation: .init(gifWidth: 1, gifHeight: 1, frames: frames))
        let vfs = try wallpaper([["image": "tile", "origin": "48 32 0", "size": "10 10"]], files: ["materials/tile.tex": tex])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try Dictionary(uniqueKeysWithValues: vfs.listFiles().map { ($0, try vfs.readData($0)) })
        try PackageWriter.write(files: files, to: directory.appendingPathComponent("scene.pkg"))
        let r = try await HeadlessSceneRenderer(directory: directory, width: w, height: h)
        #expect(try rgb(pixels(r), 48, 32) == [255, 0, 0])
        #expect(try rgb(pixels(r, dt: 0.125), 48, 32) == [0, 255, 0])
        #expect(try rgb(pixels(r, dt: 0.25), 48, 32) == [0, 255, 0])
        #expect(try rgb(pixels(r, dt: 0.125), 48, 32) == [255, 0, 0])
    }

    @Test func boundVectorsAndMalformedHierarchy() async throws {
        let raw = Data(#"{"value":"1 2 3","user":"color","script":"update","scriptproperties":{"speed":2}}"#.utf8)
        let binding = try JSONDecoder().decode(SceneBoundValue<SIMD3<Float>>.self, from: raw)
        #expect(binding.value == [1, 2, 3] && binding.user == "color" && binding.script == "update")
        #expect(binding.scriptProperties["speed"] == .number(2))
        let cycle = try wallpaper([
            ["id": 1, "parent": 2, "image": "util/white"], ["id": 2, "parent": 1, "composition": true]
        ])
        await #expect(throws: KabeError.self) { try await headless(cycle) }
    }
}
