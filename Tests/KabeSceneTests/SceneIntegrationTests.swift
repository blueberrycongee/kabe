import AVFoundation
import CoreVideo
import Foundation
import KabeAssets
import KabeCore
import KabeShader
import Metal
import Testing
@testable import KabeScene

extension KabeSceneTests {
    @Test func soundLayerPlaysAndPausesWithVisibility() async throws {
        var wav = Data("RIFF".utf8)
        func word<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        word(UInt32(36 + 1600)); wav.append(contentsOf: "WAVEfmt ".utf8)
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1)); word(UInt32(8000)); word(UInt32(16000))
        word(UInt16(2)); word(UInt16(16)); wav.append(contentsOf: "data".utf8); word(UInt32(1600))
        wav.append(Data(count: 1600))
        let vfs = try wallpaper(
            [["id": 5, "sound": ["silence.wav"], "visible": ["value": true, "user": "on"], "volume": 0]],
            files: ["silence.wav": wav])
        let device = try #require(MTLCreateSystemDefaultDevice()), queue = try #require(device.makeCommandQueue())
        let scene = try await SceneRenderer(vfs: vfs, device: device)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 8, height: 8, mipmapped: false)
        d.usage = .renderTarget
        let target = try #require(device.makeTexture(descriptor: d))
        func frame() throws {
            let cb = try #require(queue.makeCommandBuffer())
            try scene.render(to: target, commandBuffer: cb, deltaTime: 1 / 60)
            cb.commit(); cb.waitUntilCompleted()
            #expect(cb.status == .completed)
        }
        try frame()
        let sound = try #require(scene.sounds[5])
        #expect(sound.trackInfos.count == 1 && sound.isEngineRunning && sound.masterVolume == 0)
        scene.updateUserProperties(["on": .bool(false)])
        try frame()
        #expect(!sound.isEngineRunning)
    }

    @Test func allBuiltinEffectsInOneSubcomposition() async throws {
        let effects: [JSON] = BuiltinAssetsProvider.effectNames.map { ["file": "effects/\($0)/effect.json"] }
        #expect(effects.count == 37)
        let child = try data(["objects": [["id": 1, "image": "util/white", "size": "18 18"]]])
        let vfs = try wallpaper(
            [
                [
                    "id": 1, "composition": "layers/sub.json", "origin": "48 32 0",
                    "effects": effects, "visible": ["value": true, "user": "on"]
                ]
            ],
            general: ["clearcolor": "0 0 0.05"], files: ["layers/sub.json": child])
        let r = try await headless(vfs)
        let live = try pixels(r, dt: 0.1)
        r.renderer.updateUserProperties(["on": .bool(false)])
        #expect(try live != pixels(r))
    }

    @Test func builtinWaterwavesRespectsOpacityMask() async throws {
        // With a black opacity mask (mask=0), builtin waterwaves must produce zero distortion across frames.
        let masked = try wallpaper(
            [
                [
                    "id": 1, "image": "util/noise", "size": "64 64", "origin": "48 32 0",
                    "effects": [
                        [
                            "file": "effects/waterwaves/effect.json",
                            "passes": [[
                                "constantshadervalues": ["scale": 30, "speed": 4, "strength": 0.25],
                                "textures": [NSNull(), "util/black"]
                            ]]
                        ]
                    ]
                ]
            ],
            general: ["clearcolor": "0 0 0"])
        let rMasked = try await headless(masked)
        let frameA = try pixels(rMasked, dt: 0.2)
        let frameB = try pixels(rMasked, dt: 0.7)
        #expect(frameA == frameB)

        // With a white opacity mask (mask=1), builtin waterwaves animates across frames.
        let unmasked = try wallpaper(
            [
                [
                    "id": 1, "image": "util/noise", "size": "64 64", "origin": "48 32 0",
                    "effects": [
                        [
                            "file": "effects/waterwaves/effect.json",
                            "passes": [[
                                "constantshadervalues": ["scale": 30, "speed": 4, "strength": 0.25],
                                "textures": [NSNull(), "util/white"]
                            ]]
                        ]
                    ]
                ]
            ],
            general: ["clearcolor": "0 0 0"])
        let rUnmasked = try await headless(unmasked)
        let uA = try pixels(rUnmasked, dt: 0.2)
        let uB = try pixels(rUnmasked, dt: 0.7)
        #expect(uA != uB)
    }

    @Test func perspectiveNearClippingAndOrthographicFitCover() async throws {
        let vfs = try wallpaper(
            [["image": "util/white", "size": "2 2", "origin": "0 0 -4"]],
            general: ["orthogonalprojection": false, "fov": 90, "nearz": ["value": 0.1, "user": "near"], "farz": 20])
        let r = try await headless(vfs)
        let perspective = try pixels(r)
        #expect(rgb(perspective, 48, 32).x == 255 && rgb(perspective, 56, 32).x == 0)
        r.renderer.updateUserProperties(["near": .number(6)])
        #expect(try rgb(pixels(r), 48, 32) == .zero)
        let ortho = try await headless(
            wallpaper(
                [["image": "util/white", "size": "64 64", "origin": "32 32 0"]],
                general: ["orthogonalprojection": ["width": 64, "height": 64]]))
        ortho.renderer.aspectMode = .fit
        #expect(try rgb(pixels(ortho), 7, 32) == .zero)
        ortho.renderer.aspectMode = .cover
        #expect(try rgb(pixels(ortho), 7, 32).x == 255)
    }

    @Test func realScriptEffectAndAnimationProxies() async throws {
        let script = """
            export var scriptProperties=createScriptProperties().addSlider({name:'power',value:0.1}).finish();
            export function update(v){
                const fx=thisLayer.getEffect('Paint');
                const a=thisLayer.getAnimation('track');
                a.pause();a.frame=7;a.rate=3;
                fx.strength=scriptProperties.power;
                thisScene.getLayer('label').text='Frame '+a.frame;
                return !a.isPlaying();
            }
            """
        let r = try await headless(
            wallpaper(
                [
                    [
                        "id": 1, "image": "util/white", "size": "12 12", "origin": "48 32 0",
                        "visible": ["value": true, "script": "scripts/paint.js", "scriptproperties": ["power": 1]],
                        "effects": [
                            [
                                "name": "Paint", "file": "effects/tint/effect.json",
                                "passes": [["constantshadervalues": ["color": "0 1 0", "strength": 0]]]
                            ]
                        ],
                        "animationlayers": [["name": "track"]]
                    ],
                    ["id": 2, "name": "label", "text": "untouched", "origin": "48 55 0", "size": "80 16", "pointsize": 10]
                ], files: ["scripts/paint.js": Data(script.utf8)]))
        let frame = try pixels(r)
        #expect(rgb(frame, 48, 32) == [0, 255, 0])
        #expect(r.renderer.bridge.layers[1].text == "Frame 7")
        #expect(r.renderer.bridge.layers[0].animations[0].rate == 3)
    }

    @Test func boxTrailsAndCPForces() async throws {
        let f: JSON = [
            "flags": ["worldspace": true], "maxcount": 8,
            "emitter": [
                ["name": "boxrandom", "instantaneous": 3, "rate": 0, "distancemin": "-3 -3 0", "distancemax": "3 3 0"]
            ],
            "initializer": [
                ["name": "sizerandom", "min": 3, "max": 3], ["name": "velocityrandom", "min": "20 0 0", "max": "20 0 0"],
                ["name": "colorrandom", "min": "0 1 0", "max": "0 1 0"], ["name": "rotationrandom", "min": 30, "max": 30],
                ["name": "angularvelocityrandom", "min": 30, "max": 30]
            ],
            "renderer": [["name": "spritetrail", "length": 0.5], ["name": "rope"]],
            "operator": [
                ["name": "movement", "drag": 0.5], ["name": "angularmovement"],
                ["name": "controlpointattract", "controlpoint": 1, "strength": 20],
                ["name": "collisionbounds", "min": "-25 -20 0", "max": "25 20 0", "bounce": 1]
            ],
            "controlpoint": [["id": 1, "locktocursor": true]]
        ]
        let r = try await headless(
            wallpaper(
                [["id": 4, "particle": "p.json", "origin": ["value": "30 32 0", "user": "pos"]]], files: ["p.json": data(f)]))
        let initial = try pixels(r)
        var green = 0
        for y in 24..<40 { for x in 10..<40 where rgb(initial, x, y).y > 100 { green += 1 } }
        #expect(green > 16)
        r.renderer.updateUserProperties(["pos": .string("40 32 0")])
        #expect(try pixels(r) == initial)  // Already emitted particles remain world-locked.
        r.renderer.updatePointer(normalized: [1, 0.5], leftDown: false)
        #expect(try pixels(r, dt: 0.1) != initial)
    }

    @Test func embeddedVideoReachesSceneTexture() async throws {
        // Local synthetic video, no network, microphone or capture permission.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 16, AVVideoHeightKey: 16
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var storage: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &storage) == kCVReturnSuccess)
        let pixel = try #require(storage)
        CVPixelBufferLockBaseAddress(pixel, [])
        let bytes = try #require(CVPixelBufferGetBaseAddress(pixel))
        bytes.initializeMemory(as: UInt32.self, repeating: 0xffff0000, count: CVPixelBufferGetBytesPerRow(pixel) * 16 / 4)
        CVPixelBufferUnlockBaseAddress(pixel, [])
        try #require(adaptor.append(pixel, withPresentationTime: .zero))
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        let mp4 = try Data(contentsOf: url)
        let tex = try TexWriter.write(
            format: .rgba8888, images: [[.init(width: 16, height: 16, data: mp4)]], freeImageFormat: 35, isVideo: true)
        let r = try await headless(
            wallpaper([["image": "movie", "origin": "48 32 0", "size": "16 16"]], files: ["materials/movie.tex": tex]))
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            let frame = try pixels(r, dt: 0.02), c = rgb(frame, 48, 32)
            if c.x > 180 && c.y < 40 && c.z < 40 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Embedded red MP4 never reached the Metal scene target")
    }

    @Test func composeLayerCopiesBackgroundAndNumericColorBlendModeAdds() async throws {
        // Blue backdrop + compose layer copying background + numeric additive (colorBlendMode = 9) red square.
        let r = try await headless(
            wallpaper([
                ["image": "util/white", "origin": "48 32 0", "size": "96 64", "color": "0 0 1"],
                ["image": "models/util/composelayer.json", "copybackground": true, "origin": "48 32 0", "size": "96 64"],
                ["image": "util/white", "origin": "48 32 0", "size": "32 32", "color": "1 0 0", "colorBlendMode": 9],
            ]))
        let frame = try pixels(r, dt: 0.016)
        let outer = rgb(frame, 8, 8)
        let center = rgb(frame, 48, 32)
        // Compose layer must preserve the blue backdrop (not overwrite with white!).
        #expect(outer.x < 10 && outer.y < 10 && outer.z > 240)
        // Numeric colorBlendMode 9 (additive) over blue backdrop produces magenta (R ~ 255, G ~ 0, B ~ 255).
        #expect(center.x > 240 && center.y < 10 && center.z > 240)
    }

    @Test func createLayerFromInitialConfigClonesEffectsAndPassScripts() async throws {
        let controllerScript = """
        'use strict';
        let cloned = false;
        export function update(value) {
            if (!cloned) {
                cloned = true;
                const cfg = thisScene.getInitialLayerConfig('base');
                delete cfg.id;
                cfg.name = 'clone';
                cfg.visible = true;
                const layer = thisScene.createLayer(cfg);
                thisScene.sortLayer(layer, thisScene.getLayerIndex('base') + 1);
                shared.tintAmount = 1.0;
            }
            return value;
        }
        """
        let tintFrag = """
        uniform sampler2D g_Texture0;
        uniform float u_tint; // {"material":"Tint","default":0}
        varying vec2 v_TexCoord;
        void main() {
            vec4 c = texSample2D(g_Texture0, v_TexCoord);
            gl_FragColor = vec4(1.0 - u_tint, u_tint, 0.0, c.a);
        }
        """
        let tintVert = """
        uniform mat4 g_ModelViewProjectionMatrix;
        attribute vec3 a_Position;
        attribute vec2 a_TexCoord;
        varying vec2 v_TexCoord;
        void main() {
            gl_Position = mul(vec4(a_Position, 1.0), g_ModelViewProjectionMatrix);
            v_TexCoord = a_TexCoord;
        }
        """
        let tintEffectJSON = """
        { "passes": [ { "material": "materials/effects/tint.json" } ] }
        """
        let tintMatJSON = """
        { "passes": [ { "shader": "effects/tint", "blending": "normal", "cullmode": "nocull", "depthtest": "disabled", "depthwrite": "disabled" } ] }
        """
        let r = try await headless(
            wallpaper([
                [
                    "id": 10,
                    "name": "base",
                    "image": "util/white",
                    "origin": "48 32 0",
                    "size": "96 64",
                    "color": "1 1 1",
                    "visible": false,
                    "effects": [[
                        "file": "effects/tint/effect.json",
                        "name": "TintEffect",
                        "visible": true,
                        "passes": [[
                            "constantshadervalues": [
                                "Tint": [
                                    "script": "'use strict'; export function update(v) { return shared.tintAmount === undefined ? v : shared.tintAmount; }",
                                    "value": 0,
                                ]
                            ]
                        ]]
                    ]],
                ],
                [
                    "id": 11,
                    "name": "controller",
                    "origin": "48 32 0",
                    "visible": ["script": controllerScript, "value": true],
                ],
            ], files: [
                "effects/tint/effect.json": Data(tintEffectJSON.utf8),
                "materials/effects/tint.json": Data(tintMatJSON.utf8),
                "shaders/effects/tint.vert": Data(tintVert.utf8),
                "shaders/effects/tint.frag": Data(tintFrag.utf8),
            ]))
        _ = try pixels(r, dt: 0.016)
        let frame = try pixels(r, dt: 0.016)
        let center = rgb(frame, 48, 32)
        // Cloned layer starts red, then its cloned TintEffect pass script reads shared.tintAmount = 1.0 -> pure green!
        #expect(center.x < 15 && center.y > 240 && center.z < 15)
    }

    @Test func workshopIdRemapsCreateLayerAndDynamicScriptPropertiesBindUser() async throws {
        let barScript = """
        'use strict';
        export let __workshopId = '2652493753';
        export var scriptProperties = createScriptProperties()
            .addCheckbox({ name: 'useBlue', label: 'Blue', value: false })
            .finish();
        let spawned = null;
        export function init(value) {
            spawned = thisScene.createLayer('models/bar.json');
            spawned.origin = new Vec3(48, 32, 0);
            spawned.size = new Vec2(32, 32);
            return value;
        }
        export function update(value) {
            if (spawned) {
                spawned.color = scriptProperties.useBlue ? new Vec3(0, 0, 1) : new Vec3(1, 0, 0);
            }
            return value;
        }
        """
        let barModel = """
        { "width": 32, "height": 32, "material": "materials/workshop/2652493753/bar.json" }
        """
        let barMaterial = """
        { "passes": [{ "shader": "genericimage2", "blending": "normal", "cullmode": "nocull", "depthtest": "disabled", "depthwrite": "disabled", "textures": ["util/white"] }] }
        """
        let r = try await headless(
            wallpaper([
                [
                    "id": 1,
                    "name": "spawner",
                    "origin": "0 0 0",
                    "visible": [
                        "script": barScript,
                        "scriptproperties": [
                            "useBlue": ["user": "altblue", "value": false]
                        ],
                        "value": true,
                    ],
                ],
            ], files: [
                "models/workshop/2652493753/bar.json": Data(barModel.utf8),
                "materials/workshop/2652493753/bar.json": Data(barMaterial.utf8),
            ]))
        let redFrame = try pixels(r, dt: 0.016)
        let red = rgb(redFrame, 48, 32)
        #expect(red.x > 240 && red.y < 15 && red.z < 15)
        #expect(r.renderer.runtimeWarnings.isEmpty)

        // Toggle user property bound inside scriptproperties -> live update to blue!
        r.renderer.updateUserProperties(["altblue": .bool(true)])
        let blueFrame = try pixels(r, dt: 0.016)
        let blue = rgb(blueFrame, 48, 32)
        #expect(blue.x < 15 && blue.y < 15 && blue.z > 240)
    }

    @Test func brokenLayerEffectAndScriptAreIsolatedWithoutCrashingScene() async throws {
        let r = try await headless(
            wallpaper([
                [
                    "id": 1,
                    "name": "backdrop",
                    "image": "util/white",
                    "origin": "48 32 0",
                    "size": "96 64",
                    "color": "0 1 0",
                    "alpha": ["script": "this is invalid js {{{", "value": 1.0],
                    "effects": [[
                        "file": "effects/nonexistent_effect/effect.json",
                        "name": "MissingEffect",
                        "visible": true,
                    ]],
                ],
                [
                    "id": 2,
                    "name": "broken_layer",
                    "image": "models/completely_missing_model.json",
                    "origin": "48 32 0",
                    "size": "32 32",
                ],
            ]))
        let frame = try pixels(r, dt: 0.016)
        let center = rgb(frame, 48, 32)
        // Scene still renders the healthy green backdrop cleanly despite the broken script, effect, and sibling layer!
        #expect(center.x < 15 && center.y > 240 && center.z < 15)
        #expect(r.renderer.runtimeWarnings.count >= 3)
    }
}
