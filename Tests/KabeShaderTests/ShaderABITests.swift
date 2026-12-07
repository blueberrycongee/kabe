import KabeShader
import Metal
import Testing

struct ShaderABITests {
    @Test(arguments: [false, true]) func renderFromReflectedOffsets(cli: Bool) async throws {
        let tools = cli ? ShaderCLIFallback.discover() : nil
        if cli && tools == nil { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let compiler = ShaderCompiler(device: device, cacheDirectory: nil)
        let source = try ShaderTranspiler(cliFallback: tools).transpile(vertexSource: """
        uniform float alpha; uniform vec3 tint;
        attribute vec4 a_Position;
        void main(){ gl_Position=a_Position; }
        """, fragmentSource: """
        uniform vec2 taps[2]; uniform mat2 basis; uniform vec3 tint; uniform float alpha; uniform bool enabled;
        void main(){
            gl_FragColor=vec4(tint.b+alpha, taps[1].y, mul(basis,vec2(0,1)).x, enabled ? g_Time : 0.0);
        }
        """)
        #expect(source.reflection.globalUniforms == ["g_Time"])
        let program = try await compiler.compile(source)
        let state = try await compiler.makeRenderPipeline(for: program, colorPixelFormat: .rgba32Float)
        let pixel = try draw(device, state, program.reflection)
        #expect(pixel == SIMD4<Float>(0.375, 0.25, 0.75, 1.0))
    }

    private func draw(_ device: any MTLDevice, _ pipeline: any MTLRenderPipelineState,
                      _ reflection: ShaderReflection) throws -> SIMD4<Float> {
        let vertices = [KabeShaderVertex(position: [-1,-1,0]), KabeShaderVertex(position: [3,-1,0]), KabeShaderVertex(position: [-1,3,0])]
        let vb = try #require(device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<KabeShaderVertex>.stride, options: .storageModeShared))
        let material = try #require(device.makeBuffer(length: reflection.materialBufferSize, options: .storageModeShared))
        let globals = try #require(device.makeBuffer(length: ShaderABI.globalBufferSize, options: .storageModeShared))
        material.contents().initializeMemory(as: UInt8.self, repeating: 0, count: material.length)
        globals.contents().initializeMemory(as: UInt8.self, repeating: 0, count: globals.length)
        let fields = Dictionary(uniqueKeysWithValues: reflection.materialUniforms.map { ($0.name, $0.offset) })
        func write(_ name: String, _ relative: Int, _ value: Float) throws {
            let start = try #require(fields[name])
            material.contents().storeBytes(of: value, toByteOffset: start + relative, as: Float.self)
        }
        try write("alpha", 0, 0.125)
        try write("tint", 8, 0.25)
        try write("basis", 16, 0.75)   // mat2 column 1 starts at byte 16, not 8
        try write("taps", 16 + 4, 0.25)
        let enabled = try #require(fields["enabled"])
        material.contents().storeBytes(of: UInt32(1), toByteOffset: enabled, as: UInt32.self)
        let time = try #require(ShaderABI.globalFields.first { $0.name == "g_Time" })
        globals.contents().storeBytes(of: Float(1), toByteOffset: time.offset, as: Float.self)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
        desc.usage = .renderTarget; desc.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: desc))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        let queue = try #require(device.makeCommandQueue())
        let commands = try #require(queue.makeCommandBuffer())
        let encoder = try #require(commands.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vb, offset: 0, index: 0)
        encoder.setVertexBuffer(globals, offset: 0, index: 1); encoder.setVertexBuffer(material, offset: 0, index: 2)
        encoder.setFragmentBuffer(globals, offset: 0, index: 1); encoder.setFragmentBuffer(material, offset: 0, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding(); commands.commit(); commands.waitUntilCompleted()
        try #require(commands.status == .completed)
        var pixel = SIMD4<Float>.zero
        texture.getBytes(&pixel, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return pixel
    }
}
