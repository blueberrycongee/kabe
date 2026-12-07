import CryptoKit
import Darwin
import Foundation
import Metal

public struct CompiledShaderProgram: Sendable {
    public let vertexFunction: any MTLFunction
    public let fragmentFunction: any MTLFunction
    public let reflection: ShaderReflection
    public let cacheKey: String
}

public struct ShaderCacheStatistics: Sendable {
    public fileprivate(set) var memoryHits = 0
    public fileprivate(set) var diskLibraryHits = 0
    public fileprivate(set) var sourceCompilations = 0
    public fileprivate(set) var archiveHits = 0
    public fileprivate(set) var archiveWrites = 0
}

public actor ShaderCompiler {
    public let device: any MTLDevice
    public let cacheDirectory: URL?
    public private(set) var statistics = ShaderCacheStatistics()
    private let persistLibraries: Bool
    private let identity: String
    private var libraries: [String: any MTLLibrary] = [:]
    private var insertionOrder: [String] = []
    private static let toolchain: [String]? = {
        let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
        guard (try? runShaderTool(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"])) != nil else { return nil }
        for args in [["--sdk", "macosx", "--toolchain", "Metal", "metal"], ["--sdk", "macosx", "metal"]] {
            if (try? runShaderTool(xcrun, args + ["--version"])) != nil { return args }
        }
        return nil
    }()
    public static var supportsDiskLibraries: Bool { toolchain != nil }

    /// Binary archives work without Xcode. Optionally also persist loadable .metallib
    /// files on development machines with the offline Metal toolchain installed.
    public init(device: any MTLDevice,
                cacheDirectory: URL? = URL.cachesDirectory.appendingPathComponent("Kabe/Shaders"),
                persistLibraries: Bool = true) {
        self.device = device; self.cacheDirectory = cacheDirectory; self.persistLibraries = persistLibraries
        identity = "kabe-msl2.4-v1:\(device.registryID):\(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    public func compile(_ program: TranspiledShaderProgram) throws -> CompiledShaderProgram {
        let vk = hash([identity, program.vertexMSL]), fk = hash([identity, program.fragmentMSL])
        let vl = try library(program.vertexMSL, key: vk), fl = try library(program.fragmentMSL, key: fk)
        guard let v = vl.makeFunction(name: program.vertexFunctionName), let f = fl.makeFunction(name: program.fragmentFunctionName) else {
            throw shaderError("Metal entry point not found")
        }
        return CompiledShaderProgram(vertexFunction: v, fragmentFunction: f, reflection: program.reflection,
                                     cacheKey: hash([vk, fk, v.name, f.name]))
    }

    public func makeRenderPipeline(for program: CompiledShaderProgram, colorPixelFormat: MTLPixelFormat = .bgra8Unorm,
                                   sampleCount: Int = 1, alphaBlending: Bool = false) throws -> any MTLRenderPipelineState {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = program.vertexFunction; desc.fragmentFunction = program.fragmentFunction
        desc.rasterSampleCount = sampleCount
        let color = desc.colorAttachments[0]!
        color.pixelFormat = colorPixelFormat
        if alphaBlending {
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .sourceAlpha; color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        guard let dir = cacheDirectory else { return try device.makeRenderPipelineState(descriptor: desc) }
        let key = hash([program.cacheKey, "\(colorPixelFormat.rawValue)", "\(sampleCount)", "\(alphaBlending)"])
        let url = dir.appendingPathComponent("\(key).archive")
        let existing = MTLBinaryArchiveDescriptor()
        existing.url = url
        if FileManager.default.fileExists(atPath: url.path), let archive = try? device.makeBinaryArchive(descriptor: existing) {
            desc.binaryArchives = [archive]
            if let state = try? device.makeRenderPipelineState(descriptor: desc, options: .failOnBinaryArchiveMiss, reflection: nil) {
                statistics.archiveHits += 1
                return state
            }
            desc.binaryArchives = []
        }
        // A full disk or an outdated driver archive is not a shader compilation failure.
        if let archive = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor()),
           (try? archive.addRenderPipelineFunctions(descriptor: desc)) != nil {
            desc.binaryArchives = [archive]
            if (try? publish(url, write: { try archive.serialize(to: $0) })) != nil { statistics.archiveWrites += 1 }
        }
        return try device.makeRenderPipelineState(descriptor: desc)
    }

    private func library(_ source: String, key: String) throws -> any MTLLibrary {
        if let cached = libraries[key] { statistics.memoryHits += 1; return cached }
        let url = cacheDirectory?.appendingPathComponent("\(key).metallib")
        var lib: any MTLLibrary
        if let url, FileManager.default.fileExists(atPath: url.path), let disk = try? device.makeLibrary(URL: url) {
            lib = disk; statistics.diskLibraryHits += 1
        } else {
            let options = MTLCompileOptions()
            options.languageVersion = .version2_4
            do { lib = try device.makeLibrary(source: source, options: options) }
            catch { throw shaderError(error.localizedDescription) }
            statistics.sourceCompilations += 1
            if persistLibraries, let url, let toolchain = Self.toolchain {
                let saved: Void? = try? publish(url) { temporary in
                    let input = temporary.appendingPathExtension("metal")
                    try source.write(to: input, atomically: false, encoding: .utf8)
                    defer { try? FileManager.default.removeItem(at: input) }
                    try runShaderTool(URL(fileURLWithPath: "/usr/bin/xcrun"),
                                      toolchain + ["-std=macos-metal2.4", input.path, "-o", temporary.path])
                }
                // Archive lookup uses Metal's binary function identity, not the MSL
                // hash. Warm and cold PSOs must both reference the persisted library.
                if saved != nil, let persisted = try? device.makeLibrary(URL: url) { lib = persisted }
            }
        }
        if insertionOrder.count >= 128 { libraries.removeValue(forKey: insertionOrder.removeFirst()) }
        insertionOrder.append(key); libraries[key] = lib
        return lib
    }

    private func publish(_ url: URL, write: (URL) throws -> Void) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try write(tmp)
        guard rename(tmp.path, url.path) == 0 else { throw POSIXError(.EIO) }
    }

    private func hash(_ parts: [String]) -> String {
        var hash = SHA256()
        for piece in parts {
            let bytes = Data(piece.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
