import Foundation
import KabeCore
import KabeScript
import KabeShader
import Testing
@testable import KabeScene

@Suite(.serialized) struct SceneScriptBridgePerformanceTests {
    private func sceneData(object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "general": [:],
            "camera": [:],
            "objects": [object],
        ])
    }

    private func fields(_ json: [String: Any]) throws -> SceneFields {
        try JSONDecoder().decode(SceneFields.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func namedPropertyKeyframeAnimationStartsPausedAndIsScriptControllable() throws {
        let script = """
        'use strict';
        export function update() {
            const anim = thisLayer.getAnimation('Clock Up');
            if (!anim) {
                shared.missing = true;
                return;
            }
            if (shared.command) {
                const command = shared.command;
                shared.command = '';
                if (command === 'play') anim.play();
                else if (command === 'pause') anim.pause();
                else if (command === 'stop') anim.stop();
            }
            shared.state = {
                playing: anim.isPlaying(),
                frame: anim.frame,
                frameCount: anim.frameCount,
                rate: anim.rate,
                blend: anim.blend
            };
        }
        """
        let object: [String: Any] = [
            "id": 1,
            "type": "image",
            "image": "util/white",
            "size": "8 8",
            "visible": ["value": true, "script": script],
            "origin": [
                "value": "10 20 0",
                "animation": [
                    "c0": [["frame": 0, "value": 10], ["frame": 60, "value": 70]],
                    "c1": [["frame": 0, "value": 20], ["frame": 60, "value": 20]],
                    "options": ["fps": 60, "length": 60, "mode": "single", "name": "Clock Up"],
                ],
            ],
        ]
        let bridge = try SceneScriptBridge(SceneDocument(data: sceneData(object: object)), users: [:])
        let layer = bridge.layers[0]
        try bridge.bindScene(vfs: CompositeVFS())

        let animation = try #require(layer.getAnimation(named: "Clock Up"))
        #expect(animation.name == "Clock Up")
        #expect(!animation.isPlaying)
        #expect(animation.frameCount == 60)
        #expect(animation.rate == 1)
        #expect(animation.blend == 1)

        bridge.tick(0.5)
        #expect(layer.origin.x == 10)
        #expect(layer.origin.y == 20)
        #expect(bridge.engine?.evaluateGlobal("shared.state.playing") == .bool(false))

        _ = bridge.engine?.evaluateGlobal("shared.command='play';")
        bridge.tick(1.0 / 60.0)
        #expect(bridge.engine?.evaluateGlobal("shared.state.playing") == .bool(true))
        bridge.tick(0.25)
        #expect(abs(layer.origin.x - 25) < 0.001)
        #expect(animation.frame > 14 && animation.frame < 17)

        _ = bridge.engine?.evaluateGlobal("shared.command='pause';")
        bridge.tick(1.0 / 60.0)
        let pausedX = layer.origin.x
        bridge.tick(0.5)
        bridge.tick(0.5)
        #expect(layer.origin.x == pausedX)
        #expect(!animation.isPlaying)

        _ = bridge.engine?.evaluateGlobal("shared.command='stop';")
        bridge.tick(1.0 / 60.0)
        #expect(animation.frame == 0)
        #expect(layer.origin.x == 10)
        #expect(layer.origin.y == 20)
    }

    @Test func unchangedKeyframeOutputDoesNotBumpSceneBagRevision() throws {
        let object: [String: Any] = [
            "id": 1,
            "type": "image",
            "image": "util/white",
            "alpha": [
                "value": 1.0,
                "animation": [
                    "c0": [["frame": 0, "value": 1], ["frame": 60, "value": 1]],
                    "options": ["fps": 60, "length": 60, "mode": "loop"],
                ],
            ],
        ]
        let bridge = try SceneScriptBridge(SceneDocument(data: sceneData(object: object)), users: [:])
        let layer = bridge.layers[0]
        try bridge.bindScene(vfs: CompositeVFS())
        let revision = layer.bag.revision
        for _ in 0..<120 {
            bridge.tick(1.0 / 60.0)
        }
        #expect(layer.bag.revision == revision)
    }

    @Test func effectPassConstantLookupIsIndexedAndInvalidatesWithBagRevision() throws {
        let initial = try fields([
            "passes": [
                ["constantshadervalues": ["strength": 1, "color": "1 0 0"]],
                ["constantshadervalues": ["strength": 2, "color": "0 1 0"]],
            ]
        ])
        let effect = SceneEffect(initial)
        #expect(effect.getProperty("strength") == .number(1))
        #expect(effect.getProperty("color") == .vec3(1, 0, 0))

        for _ in 0..<10_000 {
            #expect(effect.getProperty("strength") == .number(1))
        }

        let updated = try fields([
            "passes": [["constantshadervalues": ["strength": 3, "color": "0 0 1"]]]
        ])
        effect.bag["passes"] = updated["passes"]
        #expect(effect.getProperty("strength") == .number(3))
        #expect(effect.getProperty("color") == .vec3(0, 0, 1))
    }
}
