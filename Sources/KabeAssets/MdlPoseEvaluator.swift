import Foundation
import simd

public enum MdlPoseEvaluator: Sendable {
    public static func palette(skeleton: MdlSkeleton, animation: MdlAnimation? = nil,
                               at time: TimeInterval = 0) -> [simd_float4x4] {
        var worlds: [simd_float4x4] = []
        worlds.reserveCapacity(skeleton.bones.count)
        for (i, bone) in skeleton.bones.enumerated() {
            var local = bone.bindMatrix
            if let clip = animation, i < clip.tracks.count {
                local = sample(clip, track: clip.tracks[i], at: time)
            }
            worlds.append(bone.parentIndex.map { worlds[$0] * local } ?? local)
        }
        return zip(worlds, skeleton.inverseBindMatrices).map(*)
    }

    private static func sample(_ clip: MdlAnimation, track: [MdlKeyframe], at time: Double) -> simd_float4x4 {
        let time = time.isFinite ? time : 0
        let end = Double(track.count - 1), fps = Double(clip.fps)
        func phase(_ period: Double) -> Double {
            guard period > 0 else { return 0 }
            let t = time.truncatingRemainder(dividingBy: period / fps)
            return (t < 0 ? t + period / fps : t) * fps
        }
        let frame: Double
        switch clip.mode {
        case .single: frame = min(end, max(0, time * fps))
        case .loop: frame = phase(Double(clip.frameCount))
        case .mirror:
            let p = phase(2 * end)
            frame = max(0, min(p, 2 * end - p))
        }
        let index = Int(frame) % track.count
        let a = track[index], b = track[(index + 1) % track.count]
        let t = Float(frame - floor(frame))
        let position = simd_mix(a.position, b.position, SIMD3(repeating: t))
        let scale = simd_mix(a.scale, b.scale, SIMD3(repeating: t))
        func quaternion(_ r: SIMD3<Float>) -> simd_quatf {
            simd_quatf(angle: r.z, axis: [0, 0, 1]) * simd_quatf(angle: r.y, axis: [0, 1, 0])
                * simd_quatf(angle: r.x, axis: [1, 0, 0])
        }
        var matrix = simd_float4x4(simd_slerp(quaternion(a.rotation), quaternion(b.rotation), t))
        matrix.columns.0 *= scale.x
        matrix.columns.1 *= scale.y
        matrix.columns.2 *= scale.z
        matrix.columns.3 = SIMD4(position, 1)
        return matrix
    }
}
