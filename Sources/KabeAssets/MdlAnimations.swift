import Foundation
import KabeCore

extension MdlParser {
    static func clips(_ r: inout BinaryReader, version: Int, meshCount: Int) throws -> [MdlAnimation] {
        guard (1...6).contains(version) else { throw KabeError.unsupportedVersion("MDLA \(version)") }
        let count = try r.count("clips", 0...65536)
        var result: [MdlAnimation] = []
        for _ in 0..<count {
            var id = try r.readInt32()
            while id == 0 { id = try r.readInt32() } // Optional zero padding between clips.
            try r.skip(4)
            var name = try r.readNullTerminatedString()
            if name.isEmpty { name = try r.readNullTerminatedString() }
            let raw = try r.readNullTerminatedString()
            guard let mode = MdlPlaybackMode(rawValue: raw.isEmpty ? "loop" : raw) else {
                throw KabeError.invalidFormat("Unknown clip playback mode \(raw)")
            }
            let fps = try r.finite(), frames = try r.count("frames", 1...Int(Int32.max))
            try r.skip(4)
            let bones = try r.count("animation tracks", 0...65535)
            var tracks: [[MdlKeyframe]] = []
            for _ in 0..<bones {
                try r.skip(4)
                let bytes = try r.count("key bytes"), keys = bytes / 36
                guard bytes <= r.remaining, bytes % 36 == 0, keys == 1 || keys == frames || keys == frames + 1 else {
                    throw KabeError.corruptedData("Invalid MDLA key buffer")
                }
                var track: [MdlKeyframe] = []
                track.reserveCapacity(keys)
                for _ in 0..<keys {
                    track.append(try .init(position: r.vec3(), rotation: r.vec3(), scale: r.vec3()))
                }
                tracks.append(track)
            }
            try tail(&r, version: version, frames: frames, bones: bones, meshes: meshCount)
            result.append(try .init(id: id, name: name, mode: mode, fps: fps, frameCount: frames, tracks: tracks))
        }
        while r.remaining > 0 {
            guard try r.readUInt8() == 0 else { throw KabeError.corruptedData("Unexpected MDLA trailer") }
        }
        return result
    }

    // Ancillary curves, morph weights, bounds and events are not bone keys. Consume their
    // versioned records so that subsequent clip headers stay aligned in a multi-clip section.
    private static func tail(_ r: inout BinaryReader, version: Int, frames: Int, bones: Int, meshes: Int) throws {
        func blob() throws -> Int {
            let bytes = try r.count("curve bytes")
            guard bytes % 4 == 0 else { throw KabeError.invalidFormat("Unaligned float curve") }
            try r.skip(bytes)
            return bytes
        }
        func curves() throws {
            let present = try r.readUInt8()
            guard present <= 1 else { throw KabeError.invalidFormat("Curve marker") }
            if present == 1 {
                for _ in 0..<bones { try r.skip(4); _ = try blob() }
            }
        }
        if version >= 3 {
            switch try r.readUInt32() {
            case 0:
                func isTranslation(_ word: UInt32?) -> Bool {
                    word.map { Int($0) == (frames + 1) * 4 || Int($0) == (frames + 1) * 36 } ?? false
                }
                if isTranslation(r.peekWord()) {
                    _ = try blob()
                    while r.peekWord() == 0 {
                        var look = r
                        try look.skip(4)
                        guard isTranslation(look.peekWord()) else { break }
                        r = look
                        _ = try blob()
                    }
                }
            case 1:
                let extra = try blob()
                if extra > 0 { try r.skip(4) }
                _ = try blob()
                if extra > 0 { try r.skip(4) }
            default: throw KabeError.invalidFormat("MDLA translation marker")
            }
            try curves()
        }
        if version >= 4 {
            let morph = try r.readUInt8()
            guard morph <= 1 else { throw KabeError.invalidFormat("Morph marker") }
            if morph == 1 {
                for _ in 0..<meshes {
                    if try r.readUInt32() & 1 != 0 {
                        try r.skip(4)
                        let count = try r.readUInt16()
                        for _ in 0..<count {
                            try r.skip(2)
                            guard try blob() == (frames + 1) * 4 else { throw KabeError.invalidFormat("Morph track length") }
                        }
                    }
                }
            }
        }
        if version >= 5 { try r.skip(24) }
        if version >= 6 { try curves() }
        let events = try r.count("clip events", 0...65536)
        for _ in 0..<events { try r.skip(4); _ = try r.readNullTerminatedString() }
    }
}
