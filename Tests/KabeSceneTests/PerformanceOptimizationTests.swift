import Foundation
import KabeAssets
import KabeCore
import KabeShader
import Metal
import simd
import Testing
@testable import KabeScene

@Suite(.serialized) @MainActor struct PerformanceOptimizationTests {
    @Test func cappedTextureUploadKeepsLogicalResolutionAndUVConsistent() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var base = Data()
        for i in 0..<(8 * 4) { base.append(contentsOf: [UInt8(i), 20, 40, 255]) }
        let mips = [base, Data(repeating: 30, count: 4 * 2 * 4), Data(repeating: 40, count: 2 * 1 * 4)].enumerated().map {
            TexMipmap(width: 8 >> $0.offset, height: 4 >> $0.offset, data: $0.element)
        }
        let data = try TexWriter.write(format: .rgba8888, images: [mips], imageSize: [6, 4])
        let tex = try TexParser.parse(data)
        let exact = try TexMetalUploader.upload(tex, device: device)
        #expect(exact.width == 8 && exact.height == 4 && exact.mipmapLevelCount == 3)
        let scaled = try TexMetalUploader.upload(tex, device: device, maxDimension: 4)
        #expect(scaled.width == 4 && scaled.height == 2 && scaled.mipmapLevelCount == 3)
        var scene = SceneTexture(scaled)
        scene.logicalSize = [6, 4]
        let logical = SIMD2<Float>(6, 4) * SIMD2<Float>(4, 2) / SIMD2<Float>(8, 4)
        scene.resolutionLogicalSize = logical
        scene.uv.columns.0.x = logical.x / 4
        scene.uv.columns.1.y = logical.y / 2
        #expect(scene.resolution == [4, 2, 3, 2])
        #expect(scene.uv.columns.0.x == 0.75 && scene.uv.columns.1.y == 1)
    }

    @Test func analyticalCurlIsFiniteSmoothAndDivergenceFree() {
        let p = SIMD3<Float>(0.37, -1.2, 4.8)
        let a = wpeCurlNoise(p), b = wpeCurlNoise(p + SIMD3<Float>(repeating: 0.001))
        #expect(a.x.isFinite && a.y.isFinite && a.z.isFinite)
        #expect(simd_length(a - b) < 0.1)
        let e = Float(0.002)
        let dx = (wpeCurlNoise(p + SIMD3(e, 0, 0)) - wpeCurlNoise(p - SIMD3(e, 0, 0))) / (2 * e)
        let dy = (wpeCurlNoise(p + SIMD3(0, e, 0)) - wpeCurlNoise(p - SIMD3(0, e, 0))) / (2 * e)
        let dz = (wpeCurlNoise(p + SIMD3(0, 0, e)) - wpeCurlNoise(p - SIMD3(0, 0, e))) / (2 * e)
        #expect(abs(dx.x + dy.y + dz.z) < 0.01)
    }

    @Test func largeParticleVertexBatchUsesArenaAndStillDraws() async throws {
        let scene = KabeSceneTests()
        let definition: [String: Any] = [
            "maxcount": 100, "material": "materials/dot.json",
            "emitter": [[
                "name": "sphererandom", "rate": 0, "instantaneous": 90,
                "distancemin": 2, "distancemax": 42, "directions": "1 1 0"
            ]],
            "initializer": [
                ["name": "lifetimerandom", "min": 2.0, "max": 2.0],
                ["name": "sizerandom", "min": 2, "max": 2]
            ],
            "operator": [["name": "movement"]], "renderer": [["name": "sprite"]]
        ]
        let r = try await scene.headless(scene.wallpaper(
            [["id": 7, "particle": "particles/many.json", "origin": "48 32 0"]],
            files: [
                "particles/many.json": scene.data(definition),
                "materials/dot.json": scene.data(["passes": [["shader": "genericparticle"]]])
            ]))
        let pixels = try scene.pixels(r)
        #expect(r.renderer.particleCount(layerID: 7) == 90)
        #expect(pixels.contains { $0 > 0 })
    }

    @Test func hardwareSwizzledTexturesSampleBitExactlyThroughScenePipeline() async throws {
        struct Case {
            let rgba: [UInt8]
            let format: MTLPixelFormat
            let expected: SIMD3<Int>
            let probesAlpha: Bool
        }
        let cases = [
            Case(rgba: [96, 96, 96, 255], format: .r8Unorm, expected: [96, 96, 96], probesAlpha: false),
            Case(rgba: [128, 128, 128, 128], format: .r8Unorm, expected: [128, 128, 128], probesAlpha: true),
            Case(rgba: [30, 200, 0, 255], format: .rg8Unorm, expected: [30, 200, 0], probesAlpha: false),
            Case(rgba: [30, 200, 10, 255], format: .rgba8Unorm, expected: [30, 200, 10], probesAlpha: false)
        ]
        for testCase in cases {
            let scene = KabeSceneTests()
            let tex = try TexWriter.write(
                format: .rgba8888, images: [[TexMipmap(width: 1, height: 1, data: Data(testCase.rgba))]],
                flags: [.clampUVs, .noInterpolation])
            let sampled = testCase.probesAlpha ? "vec3(c.a)" : "c.rgb"
            let fragment = """
                uniform sampler2D g_Texture0; varying vec2 uv;
                void main(){vec4 c=texSample2D(g_Texture0,uv);gl_FragColor=vec4(\(sampled),1.0);}
                """
            let r = try await scene.headless(scene.wallpaper(
                [["id": 1, "image": "probe.tex", "material": "materials/probe.json", "size": "96 64", "origin": "48 32 0"]],
                files: [
                    "materials/probe.tex": tex,
                    "materials/probe.json": scene.data(["passes": [["shader": "probe"]]]),
                    "shaders/probe.frag": Data(fragment.utf8),
                    "shaders/probe.vert": Data("""
                        attribute vec3 a_Position; attribute vec2 a_TexCoord; varying vec2 uv;
                        void main(){gl_Position=vec4(a_Position,1);uv=a_TexCoord;}
                        """.utf8)
                ]))
            let uploaded = try r.renderer.assets.sequence("probe.tex").images[0].texture
            #expect(uploaded.pixelFormat == testCase.format)
            #expect(scene.rgb(try scene.pixels(r), 48, 32) == testCase.expected)
        }
    }

    @Test func appleSiliconDepthTargetsAreMemorylessAndLDRColorTargetsStayCompact() async throws {
        let scene = KabeSceneTests()
        let r = try await scene.headless(scene.wallpaper([]))
        guard let queue = r.renderer.device.makeCommandQueue(), let commands = queue.makeCommandBuffer() else { return }
        let graph = SceneRenderGraph(
            commands: commands, gpu: r.renderer.gpu, assets: r.renderer.assets, pool: SceneTargetPool(),
            width: 32, height: 32, colorFormat: .rgba8Unorm, globals: r.renderer.frame)
        let depth = try graph.take(depth: true)
        #expect(depth.pixelFormat == .depth32Float)
        #expect(depth.storageMode == (r.renderer.device.supportsFamily(.apple1) ? .memoryless : .private))
        let color = try graph.take()
        #expect(color.pixelFormat == .rgba8Unorm)
        graph.give(depth); graph.give(color); graph.finish()
        commands.commit()
    }

    @Test func targetPoolDeduplicatesTexturesAndEvictsOldestFrameSets() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 8, height: 8, mipmapped: false)
        descriptor.storageMode = .private; descriptor.usage = [.renderTarget, .shaderRead]
        func texture() throws -> any MTLTexture { try #require(device.makeTexture(descriptor: descriptor)) }

        let dedupePool = SceneTargetPool()
        let a = try texture(), b = try texture()
        dedupePool.recycle(.init(width: 16, height: 16, textures: [a, a, b]))
        let deduped = dedupePool.acquire(width: 16, height: 16)
        #expect(deduped.count == 2)

        let evictionPool = SceneTargetPool()
        let first = try texture(), second = try texture(), third = try texture()
        evictionPool.recycle(.init(width: 16, height: 16, textures: [first]))
        evictionPool.recycle(.init(width: 16, height: 16, textures: [second]))
        evictionPool.recycle(.init(width: 16, height: 16, textures: [third]))
        let newest = evictionPool.acquire(width: 16, height: 16)
        let older = evictionPool.acquire(width: 16, height: 16)
        #expect(newest.count == 1 && ObjectIdentifier(newest[0]) == ObjectIdentifier(third))
        #expect(older.count == 1 && ObjectIdentifier(older[0]) == ObjectIdentifier(second))
        #expect(evictionPool.acquire(width: 16, height: 16).isEmpty)
    }

    @Test func resourceCachesAvoidRepeatedVFSExistsQueries() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let fixture = try makeSceneResourceFixture(device: device)
        for _ in 0..<4 {
            let image = try fixture.resources.imageSource(fixture.layer)
            let model = try #require(image.model)
            let directModel = try fixture.resources.model("models/puppet.mdl", skeleton: nil, tracks: [])
            #expect(directModel.meshes.count == 1)
            for mesh in model.meshes {
                let passes = try fixture.resources.meshPasses(mesh, material: image.material, layer: fixture.layer)
                #expect(!passes.isEmpty)
            }
            let layerPasses = try fixture.resources.layerPasses(material: image.material, defaultShader: "genericimage2", layer: fixture.layer)
            #expect(!layerPasses.isEmpty)
            let effectPasses = try fixture.resources.effects(fixture.effect, layer: fixture.layer)
            #expect(!effectPasses.isEmpty)
        }
        #expect(fixture.vfs.existsCount == 0)
    }

    @Test func resourceCachesInvalidateWhenLayerDescriptorEffectDefinitionOrMaterialRevisionsChange() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let fixture = try makeSceneResourceFixture(device: device)
        let resources = fixture.resources, layer = fixture.layer, effect = fixture.effect

        let initial = try resources.imageSource(layer)
        #expect(initial.model != nil)
        layer.bag["image"] = .string("models/plain.json")
        let plain = try resources.imageSource(layer)
        #expect(plain.model == nil)
        #expect(plain.texture == "util/white")

        layer.bag["image"] = .string("models/puppet.json")
        let restored = try resources.imageSource(layer)
        #expect(restored.model != nil)
        let descriptorBag = try resources.json("models/puppet.json", layer: layer)
        descriptorBag["width"] = .number(123)
        let descriptorUpdated = try resources.imageSource(layer)
        #expect(descriptorUpdated.descriptor["width"] == .number(123))

        let model = try #require(descriptorUpdated.model)
        let mesh = try #require(model.meshes.first)
        layer.bag["constantshadervalues"] = .object(["cacheprobe": .number(0.25)])
        let meshPasses = try resources.meshPasses(mesh, material: descriptorUpdated.material, layer: layer)
        #expect(meshPasses.contains { $0.constants["cacheprobe"] == .number(0.25) })
        let layerPasses = try resources.layerPasses(material: descriptorUpdated.material, defaultShader: "genericimage2", layer: layer)
        #expect(layerPasses.contains { $0.constants["cacheprobe"] == .number(0.25) })
        let puppetMaterialBag = try resources.json("materials/puppet.json", layer: layer)
        puppetMaterialBag["passes"] = .array([
            .object([
                "shader": .string("genericimage2"),
                "constantshadervalues": .object(["layerprobe": .number(0.5)])
            ])
        ])
        let materialInvalidatedLayerPasses = try resources.layerPasses(material: descriptorUpdated.material, defaultShader: "genericimage2", layer: layer)
        #expect(materialInvalidatedLayerPasses.contains { $0.constants["layerprobe"] == .number(0.5) })

        effect.bag["effectprobe"] = .number(0.5)
        let effectUpdated = try resources.effects(effect, layer: layer)
        #expect(effectUpdated.contains { $0.constants["effectprobe"] == .number(0.5) })

        let definitionBag = try resources.json("effects/test/effect.json", layer: layer, effect: effect)
        definitionBag["passes"] = .array([
            .object([
                "material": .string("materials/effect.json"),
                "constantshadervalues": .object(["definitionprobe": .number(0.125)])
            ])
        ])
        let definitionUpdated = try resources.effects(effect, layer: layer)
        #expect(definitionUpdated.contains { $0.constants["definitionprobe"] == .number(0.125) })

        let materialBag = try resources.json("materials/effect.json", layer: layer, effect: effect)
        materialBag["passes"] = .array([
            .object([
                "shader": .string("passthrough"),
                "constantshadervalues": .object(["materialprobe": .number(0.75)])
            ])
        ])
        let materialUpdated = try resources.effects(effect, layer: layer)
        #expect(materialUpdated.contains { $0.constants["materialprobe"] == .number(0.75) })
    }

    @Test func numericStringConstantsUseCacheAndPreserveDynamicValues() {
        let token = UUID().uuidString
        let probe = "\(token) 1 0.5, -0.25\t2"
        let expected = ShaderValue.string(probe).numbers
        let first = ShaderValue.string(probe).cachedSceneNumbers
        let countAfterFirst = SceneNumericStringCache.shared.count
        let second = ShaderValue.string(probe).cachedSceneNumbers
        #expect(first == expected)
        #expect(second == expected)
        #expect(SceneNumericStringCache.shared.count == countAfterFirst)

        let updatedProbe = probe + " 3"
        #expect(ShaderValue.string(updatedProbe).cachedSceneNumbers == expected + [3])
        let enveloped = ShaderValue.object(["value": .string(probe)])
        #expect(enveloped.cachedSceneNumbers == expected)
    }
}

private final class CountingVFS: VirtualFileSystem, @unchecked Sendable {
    private let base: CompositeVFS
    private let lock = NSLock()
    private var existsCallCount = 0

    init(files: [String: Data]) {
        base = CompositeVFS(mounts: [MemoryVFSMount(files: files)])
    }

    var existsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return existsCallCount
    }

    func resetExistsCount() {
        lock.lock()
        existsCallCount = 0
        lock.unlock()
    }

    func exists(_ path: String) -> Bool {
        lock.lock()
        existsCallCount += 1
        lock.unlock()
        return base.exists(path)
    }

    func readData(_ path: String) throws -> Data { try base.readData(path) }
    func readString(_ path: String) throws -> String { try base.readString(path) }
    func listFiles(prefix: String) -> [String] { base.listFiles(prefix: prefix) }
}

private struct SceneResourceFixture {
    let resources: SceneResources
    let layer: SceneLayer
    let effect: SceneEffect
    let vfs: CountingVFS
}

private func jsonData(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
}

private func makeSceneResourceFixture(device: any MTLDevice) throws -> SceneResourceFixture {
    let vertices = [
        MdlVertex(position: [0, 0, 0], boneWeights: [1, 0, 0, 0]),
        MdlVertex(position: [1, 0, 0], boneWeights: [1, 0, 0, 0]),
        MdlVertex(position: [0, 1, 0], boneWeights: [1, 0, 0, 0])
    ]
    let mesh = MdlMesh(
        materialPaths: ["materials/puppet.json"], vertexFormat: 0x180000B,
        vertices: vertices, indices: [0, 1, 2])
    let skeleton = try MdlSkeleton(bones: [.init(name: "root")])
    let clip = try MdlAnimation(
        id: 1, name: "idle", mode: .loop, fps: 1, frameCount: 1, tracks: [[.init()]])
    let files: [String: Data] = try [
        "models/puppet.mdl": MdlWriter.write(.init(meshes: [mesh])),
        "models/puppet.mdls": MdlWriter.writeSkeleton(skeleton),
        "models/puppet.mdla": MdlWriter.writeAnimations([clip]),
        "models/puppet.json": jsonData([
            "material": "materials/puppet.json", "model": "models/puppet.mdl", "width": 16, "height": 16
        ]),
        "models/plain.json": jsonData(["texture": "util/white", "width": 8, "height": 8]),
        "materials/puppet.json": jsonData([
            "passes": [["shader": "genericimage2", "textures": ["util/white"]]]
        ]),
        "materials/effect.json": jsonData([
            "passes": [["shader": "passthrough"]]
        ]),
        "effects/test/effect.json": jsonData([
            "passes": [["material": "materials/effect.json"]]
        ]),
        "scene.json": jsonData([
            "general": [:],
            "camera": [:],
            "objects": [[
                "id": 1,
                "image": "models/puppet.json",
                "origin": "0 0 0",
                "effects": [["file": "effects/test/effect.json"]]
            ]]
        ])
    ]
    let vfs = CountingVFS(files: files)
    let document = try SceneDocument(vfs: vfs)
    let bridge = try SceneScriptBridge(document, users: [:])
    let resources = SceneResources(device: device, vfs: vfs, bridge: bridge)
    guard let layer = bridge.layers.first, let effect = layer.effects.first else {
        throw KabeError.invalidFormat("Incomplete SceneResources cache fixture")
    }
    let image = try resources.imageSource(layer)
    if let model = image.model {
        for mesh in model.meshes {
            _ = try resources.meshPasses(mesh, material: image.material, layer: layer)
        }
    }
    _ = try resources.effects(effect, layer: layer)
    vfs.resetExistsCount()
    return SceneResourceFixture(resources: resources, layer: layer, effect: effect, vfs: vfs)
}
