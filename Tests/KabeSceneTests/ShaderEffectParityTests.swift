import Foundation
import KabeShader
import Metal
import simd
import Testing
@testable import KabeScene

extension KabeSceneTests {
    @Test func globalTextureResolutionRotationTexelAndScreenABI() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 4, height: 2, mipmapped: true)
        descriptor.mipmapLevelCount = 3
        let metal = try #require(device.makeTexture(descriptor: descriptor))
        var texture = SceneTexture(metal)
        texture.logicalSize = [12, 8]
        texture.uv = simd_float3x3(columns: (SIMD3(0.2, 0.3, 0), SIMD3(0.5, 0.7, 0), SIMD3(0.11, 0.13, 1)))
        texture.spriteUV = texture.uv
        var frame = SceneFrameUniforms()
        frame.screen = [96, 64]
        let bytes = frame.bytes([0: texture])
        func field(_ name: String) throws -> UniformField { try #require(ShaderABI.globalFields.first { $0.name == name }) }
        func floats(_ name: String, _ count: Int) throws -> [Float] {
            let f = try field(name)
            var result: [Float] = []
            for i in 0..<count {
                result.append(bytes.withUnsafeBytes { $0.load(fromByteOffset: f.offset + i * 4, as: Float.self) })
            }
            return result
        }
        #expect(try floats("g_Screen", 3) == [96, 64, 1.5])
        #expect(try floats("g_TexelSize", 2) == [Float(1.0 / 96), Float(1.0 / 64)])
        #expect(try floats("g_TexelSizeHalf", 2) == [Float(0.5 / 96), Float(0.5 / 64)])
        #expect(try floats("g_Texture0Resolution", 4) == [4, 2, 12, 8])
        #expect(try floats("g_Texture0Rotation", 4) == [0.2, 0.3, 0.5, 0.7])
        #expect(try floats("g_Texture0Translation", 2) == [0.11, 0.13])
        #expect(try floats("g_Texture0Texel", 4) == [0.25, 0.5, 4, 2])
        #expect(try floats("g_Texture0MipMapInfo", 1) == [3])
        #expect(ShaderABI.globalFields.contains { $0.name == "g_EffectModelViewProjectionMatrix" })
        #expect(ShaderABI.globalFields.contains { $0.name == "g_Frametime" })
    }
}
