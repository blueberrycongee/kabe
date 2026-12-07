import Foundation
import KabeShader
import Metal
import Testing

struct ShaderEffectParityTests {
    private func render(_ fragment: String, width: Int = 1) async throws -> [SIMD4<Float>] {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let source = try ShaderTranspiler().transpile(vertexSource: """
        attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 v_UV;
        void main() { gl_Position = vec4(a_Position, 1.0); v_UV = a_TexCoord; }
        """, fragmentSource: fragment)
        let compiler = ShaderCompiler(device: device, cacheDirectory: nil)
        let program = try await compiler.compile(source)
        let pipeline = try await compiler.makeRenderPipeline(for: program, colorPixelFormat: .rgba32Float)
        let corners: [(SIMD3<Float>, SIMD2<Float>)] = [
            ([-1, -1, 0], [0, 0]), ([1, -1, 0], [1, 0]), ([1, 1, 0], [1, 1]),
            ([-1, -1, 0], [0, 0]), ([1, 1, 0], [1, 1]), ([-1, 1, 0], [0, 1])
        ]
        let vertices = corners.map { KabeShaderVertex(position: $0.0, texCoord: $0.1) }
        let vertexBuffer = try #require(device.makeBuffer(
            bytes: vertices, length: vertices.count * MemoryLayout<KabeShaderVertex>.stride, options: .storageModeShared))
        let globals = try #require(device.makeBuffer(length: ShaderABI.globalBufferSize, options: .storageModeShared))
        let material = try #require(device.makeBuffer(length: source.reflection.materialBufferSize, options: .storageModeShared))
        globals.contents().initializeMemory(as: UInt8.self, repeating: 0, count: globals.length)
        material.contents().initializeMemory(as: UInt8.self, repeating: 0, count: material.length)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: width, height: 1, mipmapped: false)
        descriptor.usage = .renderTarget; descriptor.storageMode = .shared
        let target = try #require(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        let queue = try #require(device.makeCommandQueue()), commands = try #require(queue.makeCommandBuffer())
        let encoder = try #require(commands.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBuffer(globals, offset: 0, index: 1); encoder.setVertexBuffer(material, offset: 0, index: 2)
        encoder.setFragmentBuffer(globals, offset: 0, index: 1); encoder.setFragmentBuffer(material, offset: 0, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding(); commands.commit(); await commands.completed()
        #expect(commands.status == .completed)
        var pixels = [SIMD4<Float>](repeating: .zero, count: width)
        pixels.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, 1), mipmapLevel: 0)
        }
        return pixels
    }

    private func expect(_ value: Float, _ expected: Float, accuracy: Float = 0.0001, _ label: String) {
        #expect(abs(value - expected) <= accuracy, "\(label): \(value) != \(expected)")
    }

    @Test func wallpaperEngineConstantsAndGreyscaleMatchCommonHeader() async throws {
        let pixel = try await render("""
        #include "common.h"
        void main() {
            gl_FragColor = vec4(M_PI_2 / 6.28318530718, M_PI_HALF / 1.57079632679,
                                SQRT_2 / 1.41421356237, greyscale(vec3(0.0, 1.0, 0.0)));
        }
        """)[0]
        expect(pixel.x, 1, "M_PI_2 is a full turn")
        expect(pixel.y, 1, "M_PI_HALF is half pi")
        expect(pixel.z, 1, "SQRT_2")
        expect(pixel.w, 0.59, "greyscale green weight")
    }

    @Test func rotateVec2UsesWallpaperEngineCounterClockwiseFormula() async throws {
        let pixel = try await render("""
        #include "common.h"
        void main() {
            vec2 up = rotateVec2(vec2(0.0, 1.0), M_PI_HALF);
            vec2 right = rotateVec2(vec2(1.0, 0.0), M_PI_HALF);
            gl_FragColor = vec4(up, right);
        }
        """)[0]
        expect(pixel.x, -1, "up rotated x")
        expect(pixel.y, 0, "up rotated y")
        expect(pixel.z, 0, "right rotated x")
        expect(pixel.w, 1, "right rotated y")
    }

    @Test func mulReversesOperandsForEveryMatrixShape() async throws {
        let pixel = try await render("""
        void main() {
            mat2 basis = mat2(0.0, 0.0, 0.75, 0.0);
            vec2 asMatrixVector = mul(basis, vec2(0.0, 1.0));
            vec2 asVectorMatrix = mul(vec2(0.0, 1.0), basis);
            mat2 twice = mul(basis, basis);
            gl_FragColor = vec4(asMatrixVector.x, asVectorMatrix.x, twice[1][0], 1.0);
        }
        """)[0]
        expect(pixel.x, 0, "mul(matrix, vector) reverses to vector * matrix")
        expect(pixel.y, 0.75, "mul(vector, matrix) reverses to matrix * vector")
        expect(pixel.z, 0, "mul(matrix, matrix) also reverses")
    }

    @Test func applyBlendingUsesWallpaperEngineModeTable() async throws {
        let pixels = try await render("""
        #include "common_blending.h"
        varying vec2 v_UV;
        void main() {
            vec3 base = vec3(0.2, 0.4, 0.8), blend = vec3(0.6, 0.1, 0.3), value;
            if (v_UV.x < 0.25) value = ApplyBlending(9, base, blend, 1.0);
            else if (v_UV.x < 0.5) value = ApplyBlending(18, base, blend, 1.0);
            else if (v_UV.x < 0.75) value = ApplyBlending(30, base, blend, 1.0);
            else value = ApplyBlending(31, base, blend, 0.5);
            gl_FragColor = vec4(value, 1.0);
        }
        """, width: 4)
        let expected: [SIMD3<Float>] = [
            [0.8, 0.5, 1.0],      // 9: linear dodge / add, clamped
            [0.4, 0.3, 0.5],      // 18: difference
            [0.48, 0.08, 0.24],   // 30: Wallpaper Engine tint uses max(base RGB) * tint
            [0.5, 0.45, 0.95]     // 31: unclamped additive amount
        ]
        for i in 0..<4 {
            expect(pixels[i].x, expected[i].x, "mode pixel \(i) r")
            expect(pixels[i].y, expected[i].y, "mode pixel \(i) g")
            expect(pixels[i].z, expected[i].z, "mode pixel \(i) b")
        }
    }

    @Test func hlslBranchIsSelectedForMetalTextureOrientation() throws {
        let source = try ShaderTranspiler().transpile(vertexSource: """
        attribute vec3 a_Position;
        void main() { gl_Position = vec4(a_Position, 1.0); }
        """, fragmentSource: """
        void main() {
        #if HLSL
            gl_FragColor = vec4(1.0);
        #else
            gl_FragColor = vec4(0.0);
        #endif
        }
        """)
        #expect(source.fragmentMSL.contains("1.0 , 1.0 , 1.0 , 1.0") || source.fragmentMSL.contains("float4(1"))
    }
}
