import Foundation
import KabeCore
import simd

extension BinaryWriter {
    mutating func vector<V: SIMD>(_ vector: V) where V.Scalar == Float {
        for i in 0..<V.scalarCount { float(vector[i]) }
    }

    mutating func section(_ name: String, version: Int, _ body: BinaryWriter) throws {
        try tag(name, version)
        try number(data.count + 4 + body.data.count)
        data.append(body.data)
    }
}

/// Emits mesh and skeletal fixtures. Ancillary authoring streams (morphs, clip events, etc.)
/// are omitted; this is not a lossless editor for existing MDLs.
public enum MdlWriter: Sendable {
    public static func write(_ file: MdlFile) throws -> Data {
        var w = BinaryWriter()
        let v = file.version, skins = file.meshes.first?.materialPaths.count ?? 0
        let format = file.meshes.first?.vertexFormat ?? 9
        guard (1...23).contains(v), file.meshes.allSatisfy({ $0.materialPaths.count == skins }),
              v >= 15 || file.meshes.allSatisfy({ $0.vertexFormat == format }) else {
            throw KabeError.invalidFormat("Incompatible MDL writer layout")
        }
        try w.tag("MDLV", v)
        w.put(format)
        try w.number(skins)
        try w.number(file.meshes.count)
        for m in file.meshes {
            let layout = try MdlLayout(m.vertexFormat)
            for path in m.materialPaths { try w.string(path) }
            try w.number(0)
            if v >= 17 {
                var lo = m.vertices.first?.position ?? .zero, hi = lo
                if let bounds = m.bounds { (lo, hi) = bounds }
                else {
                    for p in m.vertices { lo = simd_min(lo, p.position); hi = simd_max(hi, p.position) }
                }
                w.vector(lo); w.vector(hi)
            }
            if v >= 15 { w.put(m.vertexFormat) }
            try w.number(m.vertices.count * layout.stride)
            for vertex in m.vertices {
                for e in layout.elements {
                    switch e.bit {
                    case 0: w.vector(vertex.position)
                    case 16: w.vector(SIMD4(vertex.position, 1))
                    case 1: w.vector(vertex.normal)
                    case 2: w.vector(vertex.tangent)
                    case 23: for i in 0..<4 { w.put(vertex.boneIndices[i]) }
                    case 24: w.vector(vertex.boneWeights)
                    case 3...5:
                        w.vector(vertex.uv)
                        for _ in 2..<e.words { w.float(0) }
                    default: for _ in 0..<e.words { w.float(0) }
                    }
                }
            }
            let wide = v >= 23 && m.vertices.count > UInt16.max
            guard m.indices.count % 3 == 0 else { throw KabeError.invalidFormat("Incomplete triangle") }
            try w.number(m.indices.count * (wide ? 4 : 2))
            for index in m.indices {
                guard index < m.vertices.count else { throw KabeError.invalidFormat("Index out of range") }
                if wide { w.put(index) }
                else if let short = UInt16(exactly: index) { w.put(short) }
                else { throw KabeError.invalidFormat("Index requires MDLV0023") }
            }
            if v >= 21 { w.put(UInt16(0)) }
            if v >= 22 { try w.number(0) }
        }
        if let skeleton = file.skeleton { try addSkeleton(skeleton, to: &w) }
        if !file.animations.isEmpty { try addAnimations(file.animations, to: &w) }
        return w.data
    }

    public static func writeSkeleton(_ skeleton: MdlSkeleton) throws -> Data {
        var w = BinaryWriter()
        try addSkeleton(skeleton, to: &w)
        return w.data
    }

    public static func writeAnimations(_ clips: [MdlAnimation]) throws -> Data {
        var w = BinaryWriter()
        try addAnimations(clips, to: &w)
        return w.data
    }

    private static func addSkeleton(_ skeleton: MdlSkeleton, to w: inout BinaryWriter) throws {
        var b = BinaryWriter()
        guard let count = UInt16(exactly: skeleton.bones.count) else { throw KabeError.invalidFormat("Too many bones") }
        b.put(count); b.put(UInt16(0))
        for bone in skeleton.bones {
            try b.string(bone.name)
            b.put(bone.type)
            b.put(bone.parentIndex.map { UInt32($0) } ?? .max)
            try b.number(64)
            for i in 0..<4 { b.vector(bone.bindMatrix[i]) }
            try b.string(bone.constraintsJSON ?? "")
        }
        try w.section("MDLS", version: 1, b)
    }

    private static func addAnimations(_ clips: [MdlAnimation], to w: inout BinaryWriter) throws {
        var b = BinaryWriter()
        try b.number(clips.count)
        for clip in clips {
            guard clip.id > 0, !clip.name.isEmpty else { throw KabeError.invalidFormat("Clip needs a positive ID and name") }
            b.put(clip.id); try b.number(0)
            try b.string(clip.name); try b.string(clip.mode.rawValue)
            b.float(clip.fps)
            try b.number(clip.frameCount); try b.number(0); try b.number(clip.tracks.count)
            for track in clip.tracks {
                try b.number(0); try b.number(track.count * 36)
                for k in track { b.vector(k.position); b.vector(k.rotation); b.vector(k.scale) }
            }
            try b.number(0)
        }
        try w.section("MDLA", version: 1, b)
    }
}
