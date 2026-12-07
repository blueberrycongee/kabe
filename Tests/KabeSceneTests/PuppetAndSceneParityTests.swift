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
        #expect(model.attachments.count == 1)
        #expect(model.attachments.first?.name == "Attachment")
        #expect(model.attachments.first?.boneIndex == 40)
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

    @Test @MainActor func kobeniGenericImage4PuppetAnimatesCharacterAndAttachment() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kabe/Workshops/kobeni-wallpaper")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.json").path) else { return }
        let scene = try await HeadlessSceneRenderer(directory: root, width: 320, height: 180)
        // Disable CRT post-processing & clock so measured pixel motion comes purely from Kobeni + smoke.
        scene.renderer.updateUserProperties([
            "fxtogglecrtstyle": .bool(false),
            "toggledatetime": .bool(false),
            "toggleaudiovisualizer": .bool(false),
        ])
        _ = try scene.render(frames: 2, deltaTime: 1.0 / 30.0)
        let frameA = scene.readRGBA()
        let poseA = try #require(scene.renderer.evaluatedPoses[47])
        _ = try scene.render(frames: 150, deltaTime: 1.0 / 30.0)
        let frameB = scene.readRGBA()
        let poseB = try #require(scene.renderer.evaluatedPoses[47])
        // Verify bone 40 (cigarette hand attachment) actually moves across the idle loop.
        let posA = poseA.boneWorlds[40].columns.3
        let posB = poseB.boneWorlds[40].columns.3
        let boneDisplacement = hypot(posA.x - posB.x, posA.y - posB.y)
        #expect(boneDisplacement > 1.0)
        // Verify rendered character region (center 40% x 60%) shows strong visible pixel motion.
        var maxDelta = 0
        var movedPixels = 0
        for y in 36..<144 {
            for x in 96..<224 {
                let idx = (y * 320 + x) * 4
                let dr = abs(Int(frameA[idx]) - Int(frameB[idx]))
                let dg = abs(Int(frameA[idx + 1]) - Int(frameB[idx + 1]))
                let db = abs(Int(frameA[idx + 2]) - Int(frameB[idx + 2]))
                let d = max(dr, max(dg, db))
                if d > maxDelta { maxDelta = d }
                if d > 12 { movedPixels += 1 }
            }
        }
        #expect(maxDelta > 40)
        #expect(movedPixels > 200)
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
