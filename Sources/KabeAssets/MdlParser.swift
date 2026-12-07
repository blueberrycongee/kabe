import Foundation
import KabeCore
import simd

extension BinaryReader {
    mutating func vec3() throws -> SIMD3<Float> { try SIMD3(finite(), finite(), finite()) }
    mutating func vec4() throws -> SIMD4<Float> { try SIMD4(vec3(), finite()) }
}

// MDLV attribute order is not bit order: skinning streams precede all texture coordinates.
struct MdlLayout {
    let elements: [(bit: Int, words: Int)]
    let stride: Int
    init(_ format: UInt32) throws {
        guard format & 0x10001 != 0, format >> 26 == 0 else {
            throw KabeError.invalidFormat("Unknown MDLV vertex layout \(String(format, radix: 16))")
        }
        let prefix = [(0, 3), (16, 4), (25, 3), (1, 3), (2, 4), (23, 4), (24, 4)]
        let uvBits = Array(3...14) + Array(17...22)
        let all = prefix + uvBits.enumerated().map { ($0.element, 2 + $0.offset % 3) } + [(15, 4)]
        elements = all.filter { format & (1 << $0.0) != 0 }
        stride = elements.reduce(0) { $0 + 4 * $1.words }
    }

    func vertex(_ r: inout BinaryReader) throws -> MdlVertex {
        var v = MdlVertex()
        for e in elements {
            switch e.bit {
            case 0: v.position = try r.vec3()
            case 16: v.position = try r.vec3(); try r.skip(4)
            case 1: v.normal = try r.vec3()
            case 2: v.tangent = try r.vec4()
            case 23: v.boneIndices = try SIMD4(r.readUInt32(), r.readUInt32(), r.readUInt32(), r.readUInt32())
            case 24: v.boneWeights = try r.vec4()
            case 3...5: v.uv = try SIMD2(r.finite(), r.finite()); try r.skip((e.words - 2) * 4)
            default: try r.skip(e.words * 4)
            }
        }
        return v
    }
}

public enum MdlParser: Sendable {
    public static func parse(_ data: Data) throws -> MdlFile {
        var r = BinaryReader(data)
        let version = try r.version("MDLV", 1...23), format = try r.readUInt32()
        let skins = try r.count("skins", 0...4096), meshCount = try r.count("meshes", 0...65536)
        var meshes: [MdlMesh] = []
        for _ in 0..<meshCount {
            meshes.append(try mesh(&r, version: version, headerFormat: format, skins: skins))
        }
        var skeleton: MdlSkeleton?, animations: [MdlAnimation] = [], attachments: [MdlAttachment] = []
        while r.remaining > 0 {
            var next = r
            if try next.readUInt8() == 0 { r = next; continue }
            var probe = r
            let tag = try probe.readNullTerminatedString(maxLength: 8)
            let prefix = String(tag.prefix(4))
            guard ["MDLS", "MDLA", "MDAT", "MDLE", "MDMP"].contains(prefix) else {
                throw KabeError.unsupportedVersion(tag)
            }
            let v = try r.version(prefix, 0...9999)
            if v == 0 { continue }
            if prefix == "MDLS", v > 4 { throw KabeError.unsupportedVersion(tag) }
            // Older version-1 skeletons can omit the absolute end. Their bone records have
            // no trailer, so consume exactly those records and leave the next tag intact.
            if prefix == "MDLS", v == 1, r.peekWord() == 0 {
                try r.skip(4)
                skeleton = try bones(&r)
                continue
            }
            var body = try section(&r)
            switch prefix {
            case "MDLS": skeleton = try bones(&body)
            case "MDLA": animations += try clips(&body, version: v, meshCount: meshCount)
            case "MDAT":
                if v == 1 { attachments += try Self.attachments(&body) }
            case "MDLE", "MDMP": break // Auxiliary element transforms and morphs.
            default: throw KabeError.unsupportedVersion(tag)
            }
        }
        if let skeleton {
            let count = skeleton.bones.count
            guard animations.allSatisfy({ $0.tracks.count <= count }) else { throw KabeError.invalidFormat("Excess bone tracks") }
            for mesh in meshes where mesh.vertexFormat & 0x1800000 != 0 {
                for v in mesh.vertices {
                    for i in 0..<4 where v.boneWeights[i] != 0 && v.boneIndices[i] >= count {
                        throw KabeError.invalidFormat("Vertex references missing bone")
                    }
                }
            }
        }
        return MdlFile(version: version, meshes: meshes, skeleton: skeleton, animations: animations, attachments: attachments)
    }

    public static func parseSkeleton(_ data: Data) throws -> MdlSkeleton {
        var r = BinaryReader(data)
        _ = try r.version("MDLS", 1...4)
        var body = try section(&r)
        return try bones(&body)
    }

    public static func parseAnimations(_ data: Data, meshCount: Int = 1) throws -> [MdlAnimation] {
        guard (0...65536).contains(meshCount) else { throw KabeError.invalidFormat("MDLA mesh count") }
        var r = BinaryReader(data)
        let v = try r.version("MDLA", 1...6)
        var body = try section(&r)
        return try clips(&body, version: v, meshCount: meshCount)
    }

    private static func section(_ r: inout BinaryReader) throws -> BinaryReader {
        // Section end words are absolute file offsets, not payload lengths.
        let end = Int(try r.readUInt32())
        return try r.subsection(end == 0 ? r.remaining : end - r.offset)
    }

    private static func mesh(_ r: inout BinaryReader, version: Int, headerFormat: UInt32, skins: Int) throws -> MdlMesh {
        var materials: [String] = []
        for _ in 0..<skins { materials.append(try r.readNullTerminatedString()) }
        let flags = try r.readUInt32()
        if flags & 2 != 0 { try r.skip(4) }
        let bounds = version >= 17 ? try (r.vec3(), r.vec3()) : nil
        let format = version >= 15 ? try r.readUInt32() : headerFormat
        let layout = try MdlLayout(format), size = try r.count("vertex bytes")
        let count = size / layout.stride
        guard size % layout.stride == 0, size <= r.remaining, count <= 4_000_000 else {
            throw KabeError.corruptedData("Invalid MDLV vertex buffer")
        }
        var vertices: [MdlVertex] = []
        vertices.reserveCapacity(count)
        for _ in 0..<count { vertices.append(try layout.vertex(&r)) }
        let wide = version >= 23 && count > UInt16.max
        let indexSize = wide ? 4 : 2, byteCount = try r.count("index bytes")
        guard byteCount % (indexSize * 3) == 0, byteCount <= r.remaining else {
            throw KabeError.corruptedData("Invalid MDLV triangle buffer")
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(byteCount / indexSize)
        for _ in 0..<(byteCount / indexSize) {
            let i = wide ? try r.readUInt32() : UInt32(try r.readUInt16())
            guard i < count else { throw KabeError.invalidFormat("Triangle index \(i) out of bounds") }
            indices.append(i)
        }
        if version >= 21 {
            let uv = try r.readUInt8()
            guard uv <= 1 else { throw KabeError.invalidFormat("Unknown MDLV UV stream") }
            if try uv == 1 && r.readUInt8() != 0 {
                try r.skip(3)
                let bytes = try r.count("companion bytes")
                try r.skip(max(count * 12, bytes))
            }
            if try r.readUInt8() != 0 {
                let bytes = try r.count("part bytes")
                guard bytes % 16 == 0 else { throw KabeError.invalidFormat("Invalid MDLV part table") }
                try r.skip(bytes)
            }
        }
        if version >= 22, let groups = r.peekWord(), groups <= 65536 {
            try r.skip(4)
            for _ in 0..<groups {
                try r.skip(8)
                _ = try r.readNullTerminatedString()
                try r.skip(4)
                for _ in 0..<2 {
                    let parts = try r.count("clip parts")
                    try r.skip(parts * 4)
                }
            }
        }
        return MdlMesh(materialPaths: materials, vertexFormat: format, bounds: bounds, vertices: vertices,
                       indices: indices, usesWideIndices: wide)
    }

    private static func bones(_ r: inout BinaryReader) throws -> MdlSkeleton {
        let count = Int(try r.readUInt16())
        try r.skip(2)
        guard count <= r.remaining / 78 else { throw KabeError.corruptedData("Truncated MDLS bones") }
        var bones: [MdlBone] = []
        for _ in 0..<count {
            let name = try r.readNullTerminatedString(), type = try r.readInt32(), parent = try r.readUInt32()
            guard try r.readUInt32() == 64 else { throw KabeError.invalidFormat("Invalid MDLS matrix size") }
            let local = try simd_float4x4(columns: (r.vec4(), r.vec4(), r.vec4(), r.vec4()))
            let json = try r.readNullTerminatedString()
            bones.append(.init(name: name, parentIndex: parent == .max ? nil : Int(parent), bindMatrix: local,
                               type: type, constraintsJSON: json.isEmpty ? nil : json))
        }
        return try MdlSkeleton(bones: bones)
    }

    private static func attachments(_ r: inout BinaryReader) throws -> [MdlAttachment] {
        guard r.remaining >= 2 else { return [] }
        let count = Int(try r.readUInt16())
        guard count <= 4096 else { throw KabeError.corruptedData("Excessive MDAT attachments") }
        var result: [MdlAttachment] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            let rawBone = try r.readUInt16()
            let name = try r.readNullTerminatedString()
            let transform = try simd_float4x4(columns: (r.vec4(), r.vec4(), r.vec4(), r.vec4()))
            result.append(MdlAttachment(
                name: name,
                boneIndex: rawBone == .max ? nil : Int(rawBone),
                transform: transform))
        }
        return result
    }
}
