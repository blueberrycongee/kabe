import Foundation
import KabeCore
import simd

public struct MdlVertex: Sendable, Equatable {
    public var position: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var tangent: SIMD4<Float>
    public var uv: SIMD2<Float>
    public var boneIndices: SIMD4<UInt32>
    public var boneWeights: SIMD4<Float>

    public init(position: SIMD3<Float> = .zero, normal: SIMD3<Float> = [0, 0, 1], tangent: SIMD4<Float> = [1, 0, 0, 1],
                uv: SIMD2<Float> = .zero, boneIndices: SIMD4<UInt32> = .zero, boneWeights: SIMD4<Float> = .zero) {
        self.position = position
        self.normal = normal
        self.tangent = tangent
        self.uv = uv
        self.boneIndices = boneIndices
        self.boneWeights = boneWeights
    }
}

public struct MdlMesh: Sendable {
    public let materialPaths: [String]
    public let vertexFormat: UInt32
    public let bounds: (min: SIMD3<Float>, max: SIMD3<Float>)?
    public let vertices: [MdlVertex]
    public let indices: [UInt32]
    public let usesWideIndices: Bool
    public init(materialPaths: [String], vertexFormat: UInt32, bounds: (SIMD3<Float>, SIMD3<Float>)? = nil,
                vertices: [MdlVertex], indices: [UInt32], usesWideIndices: Bool = false) {
        self.materialPaths = materialPaths
        self.vertexFormat = vertexFormat
        self.bounds = bounds
        self.vertices = vertices
        self.indices = indices
        self.usesWideIndices = usesWideIndices
    }
}

public struct MdlBone: Sendable {
    public let name: String
    public let type: Int32
    public let parentIndex: Int?
    /// Local-to-parent transform in the rest pose.
    public let bindMatrix: simd_float4x4
    public let constraintsJSON: String?
    public init(name: String, parentIndex: Int? = nil, bindMatrix: simd_float4x4 = matrix_identity_float4x4,
                type: Int32 = 0, constraintsJSON: String? = nil) {
        self.name = name
        self.parentIndex = parentIndex
        self.bindMatrix = bindMatrix
        self.type = type
        self.constraintsJSON = constraintsJSON
    }
}

public struct MdlSkeleton: Sendable {
    public let bones: [MdlBone]
    public let inverseBindMatrices: [simd_float4x4]
    public init(bones: [MdlBone]) throws {
        var worlds: [simd_float4x4] = [], inverses: [simd_float4x4] = []
        for bone in bones {
            var world = bone.bindMatrix
            if let parent = bone.parentIndex {
                guard worlds.indices.contains(parent) else { throw KabeError.invalidFormat("Invalid parent of \(bone.name)") }
                world = worlds[parent] * world
            }
            let inverse = world.inverse
            guard (0..<4).allSatisfy({ c in (0..<4).allSatisfy { inverse[c][$0].isFinite } }) else {
                throw KabeError.invalidFormat("Singular bind matrix for \(bone.name)")
            }
            worlds.append(world)
            inverses.append(inverse)
        }
        self.bones = bones
        inverseBindMatrices = inverses
    }
}

public enum MdlPlaybackMode: String, Sendable, CaseIterable { case loop, mirror, single }

public struct MdlKeyframe: Sendable, Equatable {
    public let position: SIMD3<Float>
    public let rotation: SIMD3<Float>
    public let scale: SIMD3<Float>
    public init(position: SIMD3<Float> = .zero, rotation: SIMD3<Float> = .zero, scale: SIMD3<Float> = .one) {
        self.position = position
        self.rotation = rotation
        self.scale = scale
    }
}

public struct MdlAnimation: Sendable {
    public let id: Int32
    public let name: String
    public let mode: MdlPlaybackMode
    public let fps: Float
    /// Authored duration in frames. A track may include the terminal sample at `frameCount`.
    public let frameCount: Int
    public let tracks: [[MdlKeyframe]]
    public init(id: Int32, name: String, mode: MdlPlaybackMode, fps: Float, frameCount: Int,
                tracks: [[MdlKeyframe]]) throws {
        guard fps.isFinite, fps > 0, (1...Int(Int32.max)).contains(frameCount),
              tracks.allSatisfy({ $0.count == 1 || $0.count == frameCount || $0.count == frameCount + 1 }) else {
            throw KabeError.invalidFormat("Invalid MDLA timebase or track length")
        }
        self.id = id
        self.name = name
        self.mode = mode
        self.fps = fps
        self.frameCount = frameCount
        self.tracks = tracks
    }
}

public struct MdlAttachment: Sendable, Equatable {
    public let name: String
    public let boneIndex: Int?
    public let transform: simd_float4x4
    public init(name: String, boneIndex: Int? = nil, transform: simd_float4x4 = matrix_identity_float4x4) {
        self.name = name
        self.boneIndex = boneIndex
        self.transform = transform
    }
}

public struct MdlFile: Sendable {
    public let version: Int
    public let meshes: [MdlMesh]
    public let skeleton: MdlSkeleton?
    public let animations: [MdlAnimation]
    public let attachments: [MdlAttachment]
    public init(version: Int = 23, meshes: [MdlMesh], skeleton: MdlSkeleton? = nil, animations: [MdlAnimation] = [],
                attachments: [MdlAttachment] = []) {
        self.version = version
        self.meshes = meshes
        self.skeleton = skeleton
        self.animations = animations
        self.attachments = attachments
    }
}
