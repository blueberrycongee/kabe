import Foundation
import simd

/// Runtime input for one authored puppet animation layer.
///
/// `time` is expressed in seconds and already includes the layer's playback rate.
/// `blend` is the authored layer weight. Additive layers contribute only the
/// difference from their first keyframe; normal layers replace the underlying pose
/// using Wallpaper Engine's residual/normalized layer weighting rules.
public struct MdlPoseLayer: Sendable {
    public let animation: MdlAnimation
    public let time: Double
    public let blend: Double
    public let visible: Bool
    public let additive: Bool

    public init(animation: MdlAnimation, time: Double, blend: Double = 1, visible: Bool = true, additive: Bool = false) {
        self.animation = animation
        self.time = time
        self.blend = blend
        self.visible = visible
        self.additive = additive
    }
}

public enum MdlPoseEvaluator: Sendable {
    private struct TRS {
        var position: SIMD3<Float>
        var rotation: simd_quatf
        var scale: SIMD3<Float>
    }

    public static func boneWorlds(skeleton: MdlSkeleton, animation: MdlAnimation? = nil,
                                  at time: TimeInterval = 0) -> [simd_float4x4] {
        // Historical single-clip helper used by simple/static callers. Semantically it is
        // equivalent to one fully opaque, non-additive layer for tracks that exist, while
        // missing tracks continue to inherit the bind pose exactly as before.
        var worlds: [simd_float4x4] = []
        worlds.reserveCapacity(skeleton.bones.count)
        for (i, bone) in skeleton.bones.enumerated() {
            var local = bone.bindMatrix
            if let clip = animation, i < clip.tracks.count, !clip.tracks[i].isEmpty {
                local = matrix(sample(clip, track: clip.tracks[i], at: time))
            }
            worlds.append(bone.parentIndex.map { worlds[$0] * local } ?? local)
        }
        return worlds
    }

    public static func palette(skeleton: MdlSkeleton, animation: MdlAnimation? = nil,
                               at time: TimeInterval = 0) -> [simd_float4x4] {
        zip(boneWorlds(skeleton: skeleton, animation: animation, at: time), skeleton.inverseBindMatrices).map(*)
    }

    /// Evaluates a complete Wallpaper Engine animation-layer stack and returns world-space
    /// bone matrices (used for both skinning palettes and MDAT bone attachments).
    public static func boneWorlds(skeleton: MdlSkeleton, layers: [MdlPoseLayer]) -> [simd_float4x4] {
        struct WeightedLayer {
            let layer: MdlPoseLayer
            let poseBlend: Double
        }

        let active = layers.filter { $0.visible && $0.blend.isFinite && $0.blend != 0 }
        let totalBlend = active.reduce(0.0) { $0 + ($1.additive ? 0 : max(0, $1.blend)) }
        var residualBlend = totalBlend > 1 ? 0.0 : 1.0
        var weighted: [WeightedLayer] = []
        weighted.reserveCapacity(active.count)
        for layer in active {
            let weight = max(0, layer.blend)
            let poseBlend: Double
            if layer.additive {
                poseBlend = 0
            } else if totalBlend > 1 {
                poseBlend = weight / totalBlend
            } else {
                poseBlend = residualBlend * weight
                residualBlend = max(0, residualBlend * (1 - weight))
            }
            weighted.append(WeightedLayer(layer: layer, poseBlend: poseBlend))
        }

        var worlds: [simd_float4x4] = []
        worlds.reserveCapacity(skeleton.bones.count)
        for (boneIndex, bone) in skeleton.bones.enumerated() {
            // The reference implementation treats bind matrices as translation-only rest
            // offsets for layer residue. Puppet bind matrices in authored WE puppets are
            // translation transforms; full rotations/scales come from keyframe tracks.
            let restTranslation = SIMD3<Float>(
                bone.bindMatrix.columns.3.x, bone.bindMatrix.columns.3.y, bone.bindMatrix.columns.3.z)
            var position = restTranslation * Float(residualBlend)
            var scale = SIMD3<Float>(repeating: Float(residualBlend))
            var rotation = simd_quatf(angle: 0, axis: [0, 0, 1])

            for entry in weighted {
                let layer = entry.layer
                guard boneIndex < layer.animation.tracks.count else { continue }
                let track = layer.animation.tracks[boneIndex]
                guard let base = track.first, !track.isEmpty else { continue }
                let (frameA, frameB, frameT) = interpolation(layer.animation, track: track, at: layer.time)
                let baseRotation = quaternion(base.rotation)
                let rawBlend = Float(max(0, layer.blend))
                let poseBlend = Float(entry.poseBlend)

                let positionDelta = simd_mix(frameA.position - base.position, frameB.position - base.position, SIMD3(repeating: frameT))
                let scaleDelta = simd_mix(frameA.scale - base.scale, frameB.scale - base.scale, SIMD3(repeating: frameT))
                let rotationDelta = simd_slerp(
                    quaternion(frameA.rotation) * baseRotation.inverse,
                    quaternion(frameB.rotation) * baseRotation.inverse,
                    frameT)

                if layer.additive {
                    position += positionDelta * rawBlend
                    scale += scaleDelta * rawBlend
                    rotation = rotation * simd_slerp(simd_quatf(angle: 0, axis: [0, 0, 1]), rotationDelta, rawBlend)
                } else {
                    position += base.position * poseBlend + positionDelta * rawBlend
                    scale += base.scale * poseBlend + scaleDelta * rawBlend
                    let blendedDelta = simd_slerp(simd_quatf(angle: 0, axis: [0, 0, 1]), rotationDelta, rawBlend)
                    let blendedBase = simd_slerp(simd_quatf(angle: 0, axis: [0, 0, 1]), baseRotation, poseBlend)
                    rotation = rotation * (blendedDelta * blendedBase)
                }
            }

            // Any unfilled blend residue approaches the identity rotation rather than
            // inventing a bind rotation, matching the Windows-parity implementation.
            rotation = simd_slerp(rotation, simd_quatf(angle: 0, axis: [0, 0, 1]), Float(residualBlend))
            var local = simd_float4x4(rotation)
            local.columns.0 *= scale.x
            local.columns.1 *= scale.y
            local.columns.2 *= scale.z
            local.columns.3 = SIMD4(position, 1)
            worlds.append(bone.parentIndex.map { worlds[$0] * local } ?? local)
        }
        return worlds
    }

    /// Evaluates a complete Wallpaper Engine animation-layer stack.
    ///
    /// This intentionally does **not** lerp 4x4 matrices. Matrix lerp shears/skews skinned
    /// meshes and is the main source of tearing on dense puppet meshes. Instead every clip
    /// is sampled as TRS, normal layers contribute their first-frame pose plus the weighted
    /// delta to the current frame, additive layers contribute only that delta, rotation is
    /// composed as quaternion multiplication, and the resulting local transforms are then
    /// hierarchically concatenated before multiplication by inverse-bind matrices.
    public static func palette(skeleton: MdlSkeleton, layers: [MdlPoseLayer]) -> [simd_float4x4] {
        zip(boneWorlds(skeleton: skeleton, layers: layers), skeleton.inverseBindMatrices).map(*)
    }

    private static func interpolation(_ clip: MdlAnimation, track: [MdlKeyframe], at time: Double)
        -> (a: MdlKeyframe, b: MdlKeyframe, t: Float) {
        let end = Double(track.count - 1)
        let fps = Double(clip.fps)
        let time = time.isFinite ? time : 0
        func positivePhase(_ frames: Double) -> Double {
            guard frames > 0, fps > 0 else { return 0 }
            let period = frames / fps
            var phase = time.truncatingRemainder(dividingBy: period)
            if phase < 0 { phase += period }
            return phase * fps
        }
        let frame: Double
        switch clip.mode {
        case .single:
            frame = min(end, max(0, time * fps))
        case .loop:
            frame = positivePhase(Double(clip.frameCount))
        case .mirror:
            let mirrorEnd = max(1, end)
            let phase = positivePhase(2 * mirrorEnd)
            frame = max(0, min(phase, 2 * mirrorEnd - phase))
        }
        let index = Int(frame) % track.count
        return (track[index], track[(index + 1) % track.count], Float(frame - floor(frame)))
    }

    private static func sample(_ clip: MdlAnimation, track: [MdlKeyframe], at time: Double) -> TRS {
        let (a, b, t) = interpolation(clip, track: track, at: time)
        return TRS(
            position: simd_mix(a.position, b.position, SIMD3(repeating: t)),
            rotation: simd_slerp(quaternion(a.rotation), quaternion(b.rotation), t),
            scale: simd_mix(a.scale, b.scale, SIMD3(repeating: t)))
    }

    private static func quaternion(_ r: SIMD3<Float>) -> simd_quatf {
        // Wallpaper Engine MDLA Euler composition is Z * Y * X.
        simd_quatf(angle: r.z, axis: [0, 0, 1]) * simd_quatf(angle: r.y, axis: [0, 1, 0])
            * simd_quatf(angle: r.x, axis: [1, 0, 0])
    }

    private static func matrix(_ trs: TRS) -> simd_float4x4 {
        var matrix = simd_float4x4(trs.rotation)
        matrix.columns.0 *= trs.scale.x
        matrix.columns.1 *= trs.scale.y
        matrix.columns.2 *= trs.scale.z
        matrix.columns.3 = SIMD4(trs.position, 1)
        return matrix
    }
}
