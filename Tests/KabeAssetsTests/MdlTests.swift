import Foundation
import XCTest
import simd
@testable import KabeAssets

final class MdlTests: XCTestCase {
    // Packed independently with Python struct: MDLV17 (80-byte vertex), MDLS2, MDAT1, MDLA6.
    // Absolute section ends are 355, 370, and 618; the two bone tracks include terminal keys.
    private let golden = Data(base64Encoded: """
    TURMVjAwMTcACQAAAAEAAAABAAAAY2xvdGguanNvbgAAAAAAAACAvwAAAMAAAEDAAACAPwAAAEAAAEBADwCAAVAAAAAAAIA/
    AAAAQAAAQEAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAIC/AQAAAAAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAAAAAAIA+
    AABAPwYAAAAAAAAAAABNRExTMDAwMgBjAQAAAgAAAGhpcAALAAAA/////0AAAAAAAIA/AAAAAAAAAAAAAAAAAAAAAAAAgD8A
    AAAAAAAAAAAAAAAAAAAAAACAPwAAAAAAAIA/AAAAAAAAAAAAAIA/e30AZWFyAAwAAAAAAAAAQAAAAAAAgD8AAAAAAAAAAAAA
    AAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAAAAAAIA/AAAAAAAAAAAAAABAAAAAAAAAgD97fQAAAAAAAAAAAAAAAAAAAE1EQVQw
    MDAxAHIBAAAAAE1ETEEwMDA2AGoCAAABAAAAKQAAAAAAAABzdGVwAHNpbmdsZQAAAABAAQAAAAAAAAACAAAAAAAAAEgAAAAA
    AIA/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAIA/AACAPwAAgD8AAEBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIA/AACAPwAAgD8A
    AAAASAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAgD8AAIA/AACAPwAAAAAAAMBAAAAAAAAAAAAAAAAAAAAAAAAAgD8A
    AIA/AACAPwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    """, options: .ignoreUnknownCharacters)!

    func testIndependentCompoundModel() throws {
        let file = try MdlParser.parse(golden)
        XCTAssertEqual(file.version, 17)
        let m = try XCTUnwrap(file.meshes.first)
        XCTAssertEqual(m.materialPaths, ["cloth.json"])
        XCTAssertEqual(m.bounds?.min, [-1, -2, -3])
        XCTAssertEqual(m.vertices, [.init(position: [1, 2, 3], normal: [0, 1, 0], tangent: [0, 0, 1, -1],
                                          uv: [0.25, 0.75], boneIndices: [1, 0, 0, 0], boneWeights: [1, 0, 0, 0])])
        XCTAssertEqual(m.indices, [0, 0, 0])
        let s = try XCTUnwrap(file.skeleton)
        XCTAssertEqual(s.bones.map(\.name), ["hip", "ear"])
        XCTAssertEqual(s.bones.map(\.parentIndex), [nil, 0])
        XCTAssertEqual(s.bones.map(\.type), [11, 12])
        XCTAssertEqual(s.bones[1].constraintsJSON, "{}")
        XCTAssertEqual(s.inverseBindMatrices[1].columns.3, [-1, -2, 0, 1])
        let clip = try XCTUnwrap(file.animations.first)
        XCTAssertEqual(clip.id, 41)
        XCTAssertEqual(clip.name, "step")
        XCTAssertEqual(clip.frameCount, 1)
        XCTAssertEqual(clip.tracks[1].count, 2)
        checkPalette(MdlPoseEvaluator.palette(skeleton: s), translations: [.zero, .zero])
        checkPalette(MdlPoseEvaluator.palette(skeleton: s, animation: clip, at: 0.25), translations: [[1, 0, 0], [1, 2, 0]])
        checkPalette(MdlPoseEvaluator.palette(skeleton: s, animation: clip, at: 2), translations: [[2, 0, 0], [2, 4, 0]])
    }

    func testMeshVersionLadderAndAllFourCommonStrides() throws {
        for version in 1...23 {
            for format: UInt32 in [9, 15, 0x01800009, 0x0180000f] {
                let v = MdlVertex(position: [3, 5, 7], normal: [1, 0, 0], tangent: [0, 1, 0, -1],
                                  uv: [0.125, 0.75], boneIndices: [1, 2, 3, 4], boneWeights: [0.5, 0.25, 0.125, 0.125])
                let m = MdlMesh(materialPaths: ["day.json", "night.json"], vertexFormat: format,
                                vertices: [v, v, v], indices: [2, 0, 1])
                let model = try MdlParser.parse(MdlWriter.write(.init(version: version, meshes: [m, m])))
                XCTAssertEqual(model.version, version)
                XCTAssertEqual(model.meshes.count, 2)
                let mesh = model.meshes[1], read = mesh.vertices[2]
                XCTAssertEqual(mesh.materialPaths, m.materialPaths)
                XCTAssertEqual(mesh.vertexFormat, format)
                XCTAssertEqual(mesh.indices, m.indices)
                XCTAssertEqual(mesh.usesWideIndices, false)
                XCTAssertEqual(mesh.bounds?.max, version >= 17 ? v.position : nil)
                XCTAssertEqual(read.position, v.position)
                XCTAssertEqual(read.uv, v.uv)
                XCTAssertEqual(read.normal, format & 2 != 0 ? v.normal : [0, 0, 1])
                XCTAssertEqual(read.tangent, format & 4 != 0 ? v.tangent : [1, 0, 0, 1])
                XCTAssertEqual(read.boneWeights, format & 0x01000000 != 0 ? v.boneWeights : .zero)
                XCTAssertEqual(read.boneIndices, format & 0x00800000 != 0 ? v.boneIndices : .zero)
            }
        }
    }

    func testWideIndicesPreserveHighWord() throws {
        let v = MdlVertex(position: .one)
        let m = MdlMesh(materialPaths: ["m"], vertexFormat: 9, vertices: Array(repeating: v, count: 65_537),
                        indices: [0, 65_535, 65_536])
        let model = try MdlParser.parse(MdlWriter.write(.init(meshes: [m])))
        XCTAssertTrue(model.meshes[0].usesWideIndices)
        XCTAssertEqual(model.meshes[0].indices, [0, 65_535, 65_536])
    }

    func testStandaloneSectionsAndClipPlayback() throws {
        let s = try MdlSkeleton(bones: [.init(name: "root"), .init(name: "child", parentIndex: 0)])
        let keys = [MdlKeyframe(), .init(position: [4, 0, 0]), .init(position: [10, 0, 0])]
        let clips = try MdlPlaybackMode.allCases.enumerated().map { i, mode in
            try MdlAnimation(id: Int32(i + 1), name: mode.rawValue, mode: mode, fps: 2, frameCount: 2, tracks: [keys])
        }
        let stand = try MdlParser.parseSkeleton(MdlWriter.writeSkeleton(s))
        let animations = try MdlParser.parseAnimations(MdlWriter.writeAnimations(clips))
        XCTAssertEqual(animations.map(\.mode), [.loop, .mirror, .single])
        XCTAssertEqual(animations.map(\.tracks), clips.map(\.tracks))
        for (i, expected): (Int, Float) in [(0, 2), (1, 7), (2, 10)] {
            // Missing child track inherits the sampled parent, not an identity skin matrix.
            let p = MdlPoseEvaluator.palette(skeleton: stand, animation: animations[i], at: 1.25)
            checkPalette(p, translations: [[expected, 0, 0], [expected, 0, 0]])
        }
        XCTAssertEqual(MdlPoseEvaluator.palette(skeleton: s, animation: clips[0], at: -0.25)[0].columns.3.x, 7)
        var bytes = try MdlWriter.write(.init(meshes: [], skeleton: s, animations: clips))
        for omitSkeletonEnd in [false, true] {
            if omitSkeletonEnd {
                let at = try XCTUnwrap(bytes.range(of: Data("MDLS0001\0".utf8))).upperBound
                bytes.replaceSubrange(at..<at + 4, with: [0, 0, 0, 0])
            }
            let combined = try MdlParser.parse(bytes)
            XCTAssertEqual(combined.skeleton?.bones.count, 2)
            XCTAssertEqual(combined.animations.map(\.id), [1, 2, 3])
        }
    }

    func testVersionedAnimationTailsDoNotConsumeFollowingClip() throws {
        let clip = try MdlAnimation(id: 7, name: "idle", mode: .mirror, fps: 24, frameCount: 1,
                                    tracks: [[.init(), .init(position: .one)]])
        let v1 = try MdlWriter.writeAnimations([clip])
        // Strip the tag, end, count and final event count; append independently authored tails.
        let clipBody = v1[17..<v1.count - 4]
        for version in 1...6 {
            var data = Data(String(format: "MDLA%04d", version).utf8)
            data.append(contentsOf: [0, 0,0,0,0, 2,0,0,0])
            for _ in 0..<2 {
                data.append(clipBody)
                if version >= 3 {
                    data.append(contentsOf: [1,0,0,0, 0,0,0,0, 8,0,0,0])
                    data.append(Data(count: 8))
                    data.append(contentsOf: [1, 0,0,0,0, 8,0,0,0])
                    data.append(Data(count: 8))
                }
                if version >= 4 {
                    data.append(contentsOf: [1, 1,0,0,0, 0,0,128,63, 1,0, 0,0, 8,0,0,0])
                    data.append(Data(count: 8))
                }
                if version >= 5 { data.append(Data(count: 24)) }
                if version >= 6 { data.append(0) }
                data.append(contentsOf: [1,0,0,0, 0,0,0,0, 123,125,0])
            }
            let parsed = try MdlParser.parseAnimations(data)
            XCTAssertEqual(parsed.map(\.name), ["idle", "idle"])
            XCTAssertEqual(parsed.map(\.tracks), [clip.tracks, clip.tracks])
        }
    }

    func testTRSOrderAndShortestArcInterpolation() throws {
        let skeleton = try MdlSkeleton(bones: [.init(name: "root")])
        let k = MdlKeyframe(position: [7, 8, 9], rotation: [.pi / 2, .pi / 2, .pi / 2], scale: [2, 3, 4])
        let one = try MdlAnimation(id: 1, name: "TRS", mode: .single, fps: 1, frameCount: 1, tracks: [[k]])
        let m = MdlPoseEvaluator.palette(skeleton: skeleton, animation: one)[0]
        assertClose(m * SIMD4<Float>(1, 2, 3, 1), [19, 14, 7, 1])
        let a = MdlKeyframe(rotation: [0, 0, 170 * .pi / 180])
        let b = MdlKeyframe(position: [2, 0, 0], rotation: [0, 0, -170 * .pi / 180], scale: [3, 3, 3])
        let arc = try MdlAnimation(id: 2, name: "arc", mode: .single, fps: 1, frameCount: 1, tracks: [[a, b]])
        let halfway = MdlPoseEvaluator.palette(skeleton: skeleton, animation: arc, at: 0.5)[0]
        assertClose(halfway * SIMD4<Float>(1, 0, 0, 1), [-1, 0, 0, 1])
    }

    func testMalformedSectionsAndMeshIndicesThrow() throws {
        for n in [1, 8, 13, 60, 100, 175, 300, 354, 369, 480, 617] {
            XCTAssertThrowsError(try MdlParser.parse(golden.prefix(n)), "offset \(n)")
        }
        var bad = golden
        let skeleton = try XCTUnwrap(bad.range(of: Data("MDLS0002".utf8))?.lowerBound)
        bad[skeleton - 1] = 1
        XCTAssertThrowsError(try MdlParser.parse(bad))
        bad = golden
        bad[skeleton + 9] = 1
        bad[skeleton + 10] = 0
        XCTAssertThrowsError(try MdlParser.parse(bad))
        XCTAssertThrowsError(try MdlSkeleton(bones: [.init(name: "cycle", parentIndex: 0)]))
        XCTAssertThrowsError(try MdlSkeleton(bones: [.init(name: "singular", bindMatrix: simd_float4x4(diagonal: .zero))]))
        XCTAssertThrowsError(try MdlAnimation(id: 1, name: "x", mode: .loop, fps: .nan, frameCount: 1, tracks: []))
    }

    private func checkPalette(_ palette: [simd_float4x4], translations: [SIMD3<Float>],
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(palette.count, translations.count, file: file, line: line)
        for (m, t) in zip(palette, translations) {
            for i in 0..<3 { assertClose(m[i], matrix_identity_float4x4[i], file: file, line: line) }
            assertClose(m.columns.3, SIMD4(t, 1), file: file, line: line)
        }
    }

    private func assertClose(_ a: SIMD4<Float>, _ b: SIMD4<Float>, file: StaticString = #filePath, line: UInt = #line) {
        for i in 0..<4 { XCTAssertEqual(a[i], b[i], accuracy: 0.0001, file: file, line: line) }
    }

    func testAnimationLayerStackUsesTRSCompositionAndAdditiveDeltas() throws {
        let skeleton = try MdlSkeleton(bones: [.init(name: "root")])
        let baseKeys = [
            MdlKeyframe(position: [2, 0, 0], rotation: [0, 0, 0.25], scale: [1.5, 1.5, 1]),
            MdlKeyframe(position: [6, 2, 0], rotation: [0, 0, 0.75], scale: [2, 0.5, 1])
        ]
        let base = try MdlAnimation(id: 1, name: "base", mode: .single, fps: 1, frameCount: 1, tracks: [baseKeys])
        let single = MdlPoseEvaluator.palette(skeleton: skeleton, animation: base, at: 0.5)[0]
        let layered = MdlPoseEvaluator.palette(
            skeleton: skeleton, layers: [MdlPoseLayer(animation: base, time: 0.5, blend: 1)])[0]
        for column in 0..<4 {
            for row in 0..<4 { XCTAssertEqual(single[column][row], layered[column][row], accuracy: 0.0001) }
        }

        let additiveKeys = [MdlKeyframe(), MdlKeyframe(position: [10, 0, 0], rotation: [0, 0, 0.5])]
        let additive = try MdlAnimation(id: 2, name: "add", mode: .single, fps: 1, frameCount: 1, tracks: [additiveKeys])
        let additivePose = MdlPoseEvaluator.palette(
            skeleton: skeleton,
            layers: [
                MdlPoseLayer(animation: base, time: 0, blend: 1),
                MdlPoseLayer(animation: additive, time: 1, blend: 0.5, additive: true)
            ])[0]
        // The additive layer contributes half of its position delta, but does not replace
        // the underlying base pose with its own first-frame pose.
        XCTAssertEqual(additivePose.columns.3.x, 7, accuracy: 0.0001)
        XCTAssertEqual(additivePose.columns.3.y, 0, accuracy: 0.0001)
    }


}
