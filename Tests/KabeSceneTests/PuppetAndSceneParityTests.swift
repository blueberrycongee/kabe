import Foundation
import Testing
@testable import KabeScene
import KabeAssets
import KabeCore

@Suite struct PuppetAndSceneParityTests {
    @Test func conditionalUserEnvelopeParsesNameAndCondition() throws {
        let json = #"{"value":false,"user":{"name":"style","condition":"style2"}}"#.data(using: .utf8)!
        let bound = try JSONDecoder().decode(SceneBoundValue<Bool>.self, from: json)
        #expect(bound.value == false)
        #expect(bound.user == "style")
        #expect(bound.userCondition?.text == "style2")
    }

    @Test func directStringUserEnvelopeHasNoCondition() throws {
        let json = #"{"value":true,"user":"enabled"}"#.data(using: .utf8)!
        let bound = try JSONDecoder().decode(SceneBoundValue<Bool>.self, from: json)
        #expect(bound.user == "enabled")
        #expect(bound.userCondition == nil)
    }

    @Test func realKobeniPuppetParsesDenseMeshAndIdleClip() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kabe/Workshops/kobeni-wallpaper")
        let path = root.appendingPathComponent("models/kobeni character sheet_puppet.mdl")
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        let model = try MdlParser.parse(Data(contentsOf: path))
        let skeleton = try #require(model.skeleton)
        #expect(skeleton.bones.count == 71)
        #expect(model.meshes.first?.vertices.count == 4847)
        let idle = try #require(model.animations.first { $0.id == 139 || $0.name == "idle" })
        let palette = MdlPoseEvaluator.palette(
            skeleton: skeleton, layers: [MdlPoseLayer(animation: idle, time: 1.0, blend: 1)])
        #expect(palette.count == skeleton.bones.count)
        for matrix in palette {
            for column in 0..<4 {
                for row in 0..<4 { #expect(matrix[column][row].isFinite) }
            }
        }
    }

    @Test @MainActor func conditionalComboBindingTogglesKobeniVignette() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kabe/Workshops/kobeni-wallpaper")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.json").path) else { return }
        let scene = try await HeadlessSceneRenderer(directory: root, width: 160, height: 90)
        let under = try #require(scene.renderer.bridge.layers.first { $0.id == 33 })
        let vignette = try #require(under.effects.first)
        #expect(vignette.visible == false)
        scene.renderer.updateUserProperties(["style": .string("style2")])
        #expect(vignette.visible == true)
        scene.renderer.updateUserProperties(["style": .string("style1")])
        #expect(vignette.visible == false)
    }

    @Test @MainActor func realWorkshopScenesRenderWithoutScriptErrors() async throws {
        var roots = [
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Kabe/Workshops/kobeni-wallpaper")
        ]
        for id in [2083293607, 1977942743, 1230327625, 1344892657, 2090338071] {
            roots.append(URL(fileURLWithPath: "/tmp/kabe-wp-\(id)"))
        }
        var failures: [String] = []
        for root in roots where FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.json").path) {
            do {
                let scene = try await HeadlessSceneRenderer(directory: root, width: 160, height: 90)
                _ = try scene.render(frames: 8, deltaTime: 1 / 60)
                let errors = scene.renderer.bridge.engine?.logs.filter { $0.level == .error } ?? []
                if !errors.isEmpty {
                    failures.append("\(root.lastPathComponent): " + errors.map(\.message).joined(separator: " | "))
                }
            } catch {
                failures.append("\(root.lastPathComponent): \(error)")
            }
        }
        #expect(failures.isEmpty, Comment(rawValue: failures.joined(separator: "\n")))
    }


}
