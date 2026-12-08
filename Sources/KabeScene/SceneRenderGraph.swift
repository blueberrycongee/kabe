import Foundation
import KabeCore
import KabeShader
import KabeVideo
import Metal
import Synchronization
import simd

/// A free list belongs to exactly one command buffer until Metal signals completion.
/// Within that buffer an intermediate can be recycled after its last encoded read.
final class SceneTargetPool: Sendable {
    typealias List = [any MTLTexture]
    struct Completed: @unchecked Sendable { let width, height: Int; let textures: List }
    private static let retainedFrameSetLimit = 2
    private let storage = Mutex<[Completed]>([])
    func acquire(width: Int, height: Int) -> List {
        storage.withLock {
            $0.removeAll { $0.width != width || $0.height != height }
            return $0.popLast()?.textures ?? []
        }
    }
    func recycle(_ completed: Completed) {
        storage.withLock {
            var seen = Set<ObjectIdentifier>()
            let textures = completed.textures.filter { seen.insert(ObjectIdentifier($0)).inserted }
            guard !textures.isEmpty else { return }
            $0.append(Completed(width: completed.width, height: completed.height, textures: textures))
            if $0.count > Self.retainedFrameSetLimit { $0.removeFirst($0.count - Self.retainedFrameSetLimit) }
        }
    }
    func clear() { storage.withLock { $0.removeAll() } }
}

final class SceneTransientBufferPool: Sendable {
    struct Completed: @unchecked Sendable { let buffers: [any MTLBuffer] }
    private struct Stored: @unchecked Sendable { let buffer: any MTLBuffer }
    private let storage = Mutex<[Stored]>([])
    func acquire(capacity: Int) -> (any MTLBuffer)? {
        storage.withLock { pool in
            var best: Int?
            for i in pool.indices where pool[i].buffer.length >= capacity {
                if best == nil || pool[i].buffer.length < pool[best!].buffer.length { best = i }
            }
            return best.map { pool.remove(at: $0).buffer }
        }
    }
    func recycle(_ completed: Completed) {
        storage.withLock { pool in
            for buffer in completed.buffers where pool.count < 8 && !pool.contains(where: { $0.buffer === buffer }) {
                pool.append(Stored(buffer: buffer))
            }
        }
    }
    func clear() { storage.withLock { $0.removeAll() } }
}

final class SceneRenderGraph {
    let commands: any MTLCommandBuffer
    let gpu: SceneGPU
    let assets: SceneResources
    let width, height: Int
    let colorFormat: MTLPixelFormat
    var globals: SceneFrameUniforms
    let onWarning: ((String, String) -> Void)?
    private let pool: SceneTargetPool
    private var free: SceneTargetPool.List
    private var used = Set<ObjectIdentifier>()
    private var videoFrames: [ObjectIdentifier: VideoFrame] = [:]
    private var frameScratch = [UInt8](repeating: 0, count: ShaderABI.globalBufferSize)
    private var materialScratch = [UInt8](repeating: 0, count: 4096)
    private let bufferPool: SceneTransientBufferPool
    private var arenaBuffers: [any MTLBuffer] = []
    private var arenaBuffer: (any MTLBuffer)?
    private var arenaOffset = 0
    private var activeEncoder: (any MTLRenderCommandEncoder)?
    private var activeTargetID: ObjectIdentifier?
    private var activeDepthID: ObjectIdentifier?
    init(
        commands: any MTLCommandBuffer, gpu: SceneGPU, assets: SceneResources, pool: SceneTargetPool,
        width: Int, height: Int, colorFormat: MTLPixelFormat = .rgba16Float, globals: SceneFrameUniforms,
        bufferPool: SceneTransientBufferPool = SceneTransientBufferPool(),
        onWarning: ((String, String) -> Void)? = nil
    ) {
        self.commands = commands; self.gpu = gpu; self.assets = assets; self.pool = pool
        self.width = width; self.height = height; self.colorFormat = colorFormat; self.globals = globals
        self.bufferPool = bufferPool; self.onWarning = onWarning
        free = pool.acquire(width: width, height: height)
    }
    private func endActiveEncoder() {
        activeEncoder?.endEncoding()
        activeEncoder = nil; activeTargetID = nil; activeDepthID = nil
    }
    func finish() {
        endActiveEncoder()
        let completed = SceneTargetPool.Completed(
            width: width, height: height, textures: free.filter { used.contains(ObjectIdentifier($0)) })
        let completedBuffers = SceneTransientBufferPool.Completed(buffers: arenaBuffers)
        commands.addCompletedHandler { [pool, bufferPool, completed, completedBuffers, videoFrames] _ in
            // CVPixelBuffer pool memory must not be reused while Metal is still sampling it.
            withExtendedLifetime(videoFrames) {
                pool.recycle(completed)
                bufferPool.recycle(completedBuffers)
            }
        }
    }
    func give(_ texture: any MTLTexture) { used.insert(ObjectIdentifier(texture)); free.append(texture) }
    func take(quarter: Bool = false, depth: Bool = false) throws -> any MTLTexture {
        let w = quarter ? max(1, width / 4) : width, h = quarter ? max(1, height / 4) : height
        return try take(width: w, height: h, depth: depth)
    }
    func take(width w: Int, height h: Int, depth: Bool = false) throws -> any MTLTexture {
        let format: MTLPixelFormat = depth ? .depth32Float : colorFormat
        if let i = free.firstIndex(where: { $0.width == w && $0.height == h && $0.pixelFormat == format }) {
            return free.remove(at: i)
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.storageMode = depth && gpu.device.supportsFamily(.apple1) ? .memoryless : .private
        d.usage = depth ? [.renderTarget] : [.shaderRead, .renderTarget]
        guard let t = gpu.device.makeTexture(descriptor: d) else {
            throw KabeError.resourceLimitExceeded("Render graph \(w)x\(h)")
        }
        return t
    }
    private func descriptor(_ t: any MTLTexture, _ color: MTLClearColor, load: Bool) -> MTLRenderPassDescriptor {
        let d = MTLRenderPassDescriptor(), c = d.colorAttachments[0]!
        c.texture = t; c.loadAction = load ? .load : .clear; c.storeAction = .store; c.clearColor = color
        return d
    }
    func clear(_ t: any MTLTexture, _ color: MTLClearColor = MTLClearColorMake(0, 0, 0, 0)) throws {
        endActiveEncoder()
        guard let e = commands.makeRenderCommandEncoder(descriptor: descriptor(t, color, load: false)) else {
            throw KabeError.metalUnavailable
        }
        e.endEncoding()
    }

    private func renderEncoder(target: any MTLTexture, load: Bool, depth: (any MTLTexture)?) throws -> any MTLRenderCommandEncoder {
        let targetID = ObjectIdentifier(target), depthID = depth.map { ObjectIdentifier($0) }
        if load, let active = activeEncoder, activeTargetID == targetID, activeDepthID == depthID { return active }
        endActiveEncoder()
        let d = descriptor(target, MTLClearColorMake(0, 0, 0, 0), load: load)
        if let depth {
            d.depthAttachment.texture = depth; d.depthAttachment.loadAction = load ? .load : .clear
            d.depthAttachment.storeAction = depth.storageMode == .memoryless ? .dontCare : .store
            d.depthAttachment.clearDepth = 1
        }
        guard let e = commands.makeRenderCommandEncoder(descriptor: d) else { throw KabeError.metalUnavailable }
        activeEncoder = e; activeTargetID = targetID; activeDepthID = depthID
        return e
    }

    private func writeToArena(_ bytes: UnsafeRawBufferPointer) throws -> (buffer: any MTLBuffer, offset: Int) {
        guard let source = bytes.baseAddress, !bytes.isEmpty else {
            throw KabeError.resourceLimitExceeded("Transient vertex buffer write")
        }
        let alignment = 64
        var offset = (arenaOffset + alignment - 1) & ~(alignment - 1)
        if arenaBuffer == nil || offset + bytes.count > arenaBuffer!.length {
            let capacity = max(65536, (bytes.count + 4095) & ~4095)
            guard let next = bufferPool.acquire(capacity: capacity)
                ?? gpu.device.makeBuffer(length: capacity, options: .storageModeShared)
            else {
                throw KabeError.resourceLimitExceeded("Transient vertex buffer arena")
            }
            next.label = "Kabe Transient Vertex Arena"
            arenaBuffer = next; arenaBuffers.append(next); arenaOffset = 0; offset = 0
        }
        guard let buffer = arenaBuffer else { throw KabeError.metalUnavailable }
        buffer.contents().advanced(by: offset).copyMemory(from: source, byteCount: bytes.count)
        arenaOffset = offset + bytes.count
        return (buffer, offset)
    }

    func draw(
        _ pass: ScenePass, to target: any MTLTexture, inputs: [Int: SceneTexture] = [:],
        vertices: (any MTLBuffer)? = nil, vertexValues: [KabeShaderVertex]? = nil,
        indices: (any MTLBuffer)? = nil, count: Int = 6,
        transform: simd_float4x4? = nil, palette: (any MTLBuffer)? = nil, load: Bool = false,
        alpha: Bool = false, blendPreset: SceneGPU.BlendPreset? = nil, depth: (any MTLTexture)? = nil,
        preResolvedPipeline: SceneGPU.Pipeline? = nil
    ) throws {
        let slots = SceneTextureSlots(inputs)
        try drawSlots(
            pass, to: target, inputs: slots, vertices: vertices, vertexValues: vertexValues,
            indices: indices, count: count, transform: transform, palette: palette, load: load,
            alpha: alpha, blendPreset: blendPreset, depth: depth, preResolvedPipeline: preResolvedPipeline)
    }

    func drawSlots(
        _ pass: ScenePass, to target: any MTLTexture, inputs: SceneTextureSlots,
        vertices: (any MTLBuffer)? = nil, vertexValues: [KabeShaderVertex]? = nil,
        indices: (any MTLBuffer)? = nil, count: Int = 6,
        transform: simd_float4x4? = nil, palette: (any MTLBuffer)? = nil, load: Bool = false,
        alpha: Bool = false, blendPreset: SceneGPU.BlendPreset? = nil, depth: (any MTLTexture)? = nil,
        preResolvedPipeline: SceneGPU.Pipeline? = nil
    ) throws {
        if let vertexValues {
            guard !vertexValues.isEmpty else { return }
            try vertexValues.withUnsafeBytes { bytes in
                try drawEncoded(
                    pass, to: target, inputs: inputs, vertexBuffer: nil, vertexBytes: bytes, indices: indices,
                    count: count, transform: transform, palette: palette, load: load, alpha: alpha,
                    blendPreset: blendPreset, depth: depth, preResolvedPipeline: preResolvedPipeline)
            }
        } else {
            try drawEncoded(
                pass, to: target, inputs: inputs, vertexBuffer: vertices ?? gpu.clip, vertexBytes: nil,
                indices: indices, count: count, transform: transform, palette: palette, load: load,
                alpha: alpha, blendPreset: blendPreset, depth: depth, preResolvedPipeline: preResolvedPipeline)
        }
    }

    private func drawEncoded(
        _ pass: ScenePass, to target: any MTLTexture, inputs: SceneTextureSlots,
        vertexBuffer: (any MTLBuffer)?, vertexBytes: UnsafeRawBufferPointer?,
        indices: (any MTLBuffer)?, count: Int,
        transform: simd_float4x4?, palette: (any MTLBuffer)?, load: Bool,
        alpha: Bool, blendPreset: SceneGPU.BlendPreset?, depth: (any MTLTexture)?,
        preResolvedPipeline: SceneGPU.Pipeline?
    ) throws {
        let pipeline = try preResolvedPipeline ?? gpu.pipeline(pass, format: target.pixelFormat, alpha: alpha, depth: depth != nil, blendPreset: blendPreset)
        var bindings = inputs
        for i in pipeline.reflection.textureSlots {
            if pass.textures.indices.contains(i), let path = pass.textures[i].text, !path.isEmpty, !path.hasPrefix("_rt_") {
                bindings[i] = try assets.texture(path, at: Double(globals.time))
            }
            if bindings[i] == nil {
                let defaultName = pipeline.textureDefaults[i] ?? "util/white"
                if let fallbackTex = try? assets.texture(defaultName) {
                    bindings[i] = fallbackTex
                } else {
                    bindings[i] = try assets.texture("util/white")
                }
            }
        }
        let e = try renderEncoder(target: target, load: load, depth: depth)
        e.setRenderPipelineState(pipeline.state)
        if depth != nil { e.setDepthStencilState(gpu.depthState) }
        if let vertexBytes {
            if vertexBytes.count <= 4096 {
                guard let base = vertexBytes.baseAddress else { throw KabeError.resourceLimitExceeded("Vertex bytes") }
                e.setVertexBytes(base, length: vertexBytes.count, index: 0)
            } else {
                let upload = try writeToArena(vertexBytes)
                e.setVertexBuffer(upload.buffer, offset: upload.offset, index: 0)
            }
        } else if let vertexBuffer {
            e.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        }
        func bindBuffer(_ bytes: UnsafeRawPointer, _ length: Int, _ index: Int) throws {
            if length <= 4096 {
                e.setVertexBytes(bytes, length: length, index: index)
                e.setFragmentBytes(bytes, length: length, index: index)
            } else {
                let upload = try writeToArena(UnsafeRawBufferPointer(start: bytes, count: length))
                e.setVertexBuffer(upload.buffer, offset: upload.offset, index: index)
                e.setFragmentBuffer(upload.buffer, offset: upload.offset, index: index)
            }
        }
        let frameSize = ShaderABI.globalBufferSize
        if frameScratch.count < frameSize { frameScratch = [UInt8](repeating: 0, count: frameSize) }
        try frameScratch.withUnsafeMutableBytes { buf in
            globals.write(
                into: buf, textures: bindings, subset: pipeline.globalSubset,
                transformOverride: transform, useIdentityViewProjection: transform == nil)
            try bindBuffer(buf.baseAddress!, frameSize, 1)
        }
        if pipeline.usesMaterialBuffer {
            let matSize = pipeline.reflection.materialBufferSize
            if materialScratch.count < matSize { materialScratch = [UInt8](repeating: 0, count: matSize) }
            try materialScratch.withUnsafeMutableBytes { buf in
                writeMaterialBytes(pipeline.reflection, pass.constants, into: buf)
                try bindBuffer(buf.baseAddress!, matSize, 2)
            }
        }
        if pipeline.reflection.usesBones {
            guard let palette else { throw KabeError.invalidFormat("Missing skinning palette for \(pass.shader)") }
            e.setVertexBuffer(palette, offset: 0, index: 3); e.setFragmentBuffer(palette, offset: 0, index: 3)
        }
        for i in pipeline.reflection.textureSlots {
            let t = bindings[i]!
            if let f = t.videoFrame { videoFrames[ObjectIdentifier(f.pixelBuffer)] = f }
            e.setVertexTexture(t.texture, index: i); e.setFragmentTexture(t.texture, index: i)
            e.setVertexSamplerState(t.sampler ?? gpu.sampler, index: i);
            e.setFragmentSamplerState(t.sampler ?? gpu.sampler, index: i)
        }
        if let indices {
            e.drawIndexedPrimitives(
                type: .triangle, indexCount: count, indexType: .uint32, indexBuffer: indices, indexBufferOffset: 0)
        } else {
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
        }
    }

    /// Filter a single layer and return ownership of the final target. Passes never sample their own attachment.
    func effects(_ layer: SceneLayer, source: any MTLTexture, background: any MTLTexture) throws -> any MTLTexture {
        var current = source
        for effect in layer.effects where effect.visible && effect.alpha > 0 {
            let initial = current, partial = effect.alpha < 1
            var named: [String: any MTLTexture] = [:]
            var targetSequenceInput: (any MTLTexture)?
            var retired: [ObjectIdentifier: any MTLTexture] = [:]
            func retire(_ texture: any MTLTexture) { retired[ObjectIdentifier(texture)] = texture }
            func sweepRetired(protecting protected: Set<ObjectIdentifier> = []) {
                for (id, texture) in Array(retired) where texture !== current && !protected.contains(id) {
                    give(texture)
                    retired.removeValue(forKey: id)
                }
            }
            do {
                for var pass in try assets.effects(effect, layer: layer) {
                    let writesTarget = pass.target?.isEmpty == false
                    if writesTarget, targetSequenceInput == nil { targetSequenceInput = current }
                    let previous = targetSequenceInput ?? current
                    var inputs = [0: SceneTexture(current)]
                    var slots = pass.bindings
                    for (slot, name) in gpu.textureDefaults(for: pass.shader)
                    where slots[slot] == nil && name.hasPrefix("_rt_") {
                        slots[slot] = name
                    }
                    for (i, value) in pass.textures.enumerated() where slots[i] == nil {
                        if let name = value.text, name.hasPrefix("_rt_") || named[name] != nil { slots[i] = name }
                    }
                    for (slot, name) in slots {
                        let texture: any MTLTexture
                        let lower = name.lowercased()
                        if let t = named[name] {
                            texture = t
                        } else if lower == "previous" {
                            texture = previous
                        } else if lower == "original" || lower == "_rt_default" {
                            texture = initial
                        } else if lower.hasPrefix("_rt_imagelayercomposite") {
                            texture = slot == 0 ? current : initial
                        } else if lower.hasPrefix("_rt_fullframebuffer") || lower == "_rt_scene" {
                            texture = background
                        } else if lower.hasPrefix("_rt_") {
                            texture = initial
                        } else {
                            throw KabeError.invalidFormat("Unknown effect target \(name)")
                        }
                        inputs[slot] = SceneTexture(texture)
                        if pass.textures.indices.contains(slot) { pass.textures[slot] = .null }
                    }
                    let next = try take(
                        width: max(1, Int(Float(source.width) / pass.targetScale)),
                        height: max(1, Int(Float(source.height) / pass.targetScale)))
                    try draw(pass, to: next, inputs: inputs)
                    if let name = pass.target, !name.isEmpty {
                        if let old = named.updateValue(next, forKey: name) { retire(old) }
                    }
                    retire(current)
                    current = next
                    if !writesTarget { targetSequenceInput = nil }
                    var protected = Set(named.values.map { ObjectIdentifier($0) })
                    protected.insert(ObjectIdentifier(initial))
                    if let targetSequenceInput { protected.insert(ObjectIdentifier(targetSequenceInput)) }
                    sweepRetired(protecting: protected)
                }
                named.values.forEach(retire)
                if partial, current !== initial {
                    let next = try take(width: source.width, height: source.height)
                    try draw(
                        .init(shader: "#mix", constants: ["strength": .number(effect.alpha)]), to: next,
                        inputs: [0: SceneTexture(initial), 1: SceneTexture(current)])
                    retire(initial); retire(current); current = next
                }
                sweepRetired()
            } catch {
                // Fault isolation: skip only the failing effect and keep the layer's pre-effect image intact.
                named.values.forEach(retire)
                if current !== initial { retire(current) }
                current = initial
                sweepRetired()
                onWarning?(
                    "effect:\(layer.id):\(effect.name)",
                    "Effect '\(effect.name)' on '\(layer.name)' skipped: \(error.localizedDescription)")
            }
        }
        return current
    }
    func composite(_ layer: SceneLayer, over dest: any MTLTexture, source: any MTLTexture, blend: String) throws
        -> any MTLTexture
    {
        let output = try take()
        let rgb: SIMD3<Double> = layer.kind == .text ? .one : layer.color
        let modes = ["normal", "additive", "multiply", "screen", "overlay", "darken", "lighten", "subtract"]
        let mode = modes.firstIndex(of: blend.lowercased()) ?? 0
        try draw(
            .init(
                shader: "#blend",
                constants: [
                    "modulation": ShaderValue(.vec4(rgb.x, rgb.y, rgb.z, layer.alpha)),
                    "mode": .number(Double(mode))
                ]), to: output,
            inputs: [0: SceneTexture(dest), 1: SceneTexture(source)])
        give(dest); give(source)
        return output
    }
    func bloom(source: any MTLTexture, target: any MTLTexture, strength: Double, threshold: Double, tint: ShaderValue) throws {
        let a = try take(quarter: true), b = try take(quarter: true)
        try draw(
            .init(shader: "effects/downsample_quarter_bloom", constants: ["threshold": .number(threshold)]),
            to: a, inputs: [0: SceneTexture(source)])
        for (src, dst, direction) in [(a, b, "1 0"), (b, a, "0 1")] {
            try draw(
                .init(shader: "effects/blur_gaussian", constants: ["direction": .string(direction)]), to: dst,
                inputs: [0: SceneTexture(src)])
        }
        try draw(
            .init(shader: "#bloom", constants: ["strength": .number(strength), "tint": tint]), to: target,
            inputs: [0: SceneTexture(source), 1: SceneTexture(a)])
        give(a); give(b)
    }
}
