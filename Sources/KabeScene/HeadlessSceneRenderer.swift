import CoreGraphics
import Darwin
import Foundation
import ImageIO
import KabeCore
@preconcurrency import Metal
import UniformTypeIdentifiers

public struct SceneFrameTiming: Sendable {
    /// CPU thread time for scene update, encoding and submission; excludes the GPU wait.
    public let cpuMilliseconds: Double
    /// Command-buffer GPU completion minus GPU start, not wall time around waitUntilCompleted.
    public let gpuMilliseconds: Double
    public let wallMilliseconds: Double
}
public struct SceneBenchmarkResult: Sendable {
    public let frames: [SceneFrameTiming]
    public let deviceName: String
    public var averageCPUMilliseconds: Double { mean(frames.map(\.cpuMilliseconds)) }
    public var averageGPUMilliseconds: Double { mean(frames.map(\.gpuMilliseconds)) }
    private func mean(_ samples: [Double]) -> Double { samples.isEmpty ? 0 : samples.reduce(0, +) / Double(samples.count) }
}

@MainActor public final class HeadlessSceneRenderer {
    public let renderer: SceneRenderer
    public let width, height: Int
    private let queue: any MTLCommandQueue
    private let target: any MTLTexture

    public init(
        vfs: any VirtualFileSystem, scenePath: String? = nil, width: Int, height: Int,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) async throws {
        guard (1...16384).contains(width), (1...16384).contains(height) else {
            throw KabeError.invalidFormat("Invalid headless render size \(width)x\(height)")
        }
        guard let device, let queue = device.makeCommandQueue() else { throw KabeError.metalUnavailable }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        d.storageMode = .shared; d.usage = [.renderTarget, .shaderRead]
        guard let target = device.makeTexture(descriptor: d) else {
            throw KabeError.resourceLimitExceeded("Headless render target")
        }
        self.width = width; self.height = height; self.queue = queue; self.target = target
        renderer = try await SceneRenderer(vfs: vfs, scenePath: scenePath, device: device, soundEnabled: false)
    }
    public convenience init(
        directory: URL, scenePath: String? = nil, width: Int, height: Int,
        assetsPath: URL? = nil,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) async throws {
        let vfs = try WorkshopScanner(workshopRoots: []).makeRuntimeVFS(wallpaperDirectory: directory, assetsPath: assetsPath)
        try await self.init(vfs: vfs, scenePath: scenePath, width: width, height: height, device: device)
    }

    @discardableResult public func render(frames count: Int = 1, deltaTime: Double = 1 / 60) throws -> SceneBenchmarkResult {
        guard count >= 0 else { throw KabeError.invalidFormat("Negative frame count") }
        var timings: [SceneFrameTiming] = []
        for _ in 0..<count {
            let timing = try autoreleasepool {
                let wallStart = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
                let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                guard let commands = queue.makeCommandBuffer() else { throw KabeError.metalUnavailable }
                try renderer.render(to: target, commandBuffer: commands, deltaTime: deltaTime)
                commands.commit()
                let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
                commands.waitUntilCompleted()
                guard commands.status == .completed else {
                    throw KabeError.ioError(commands.error?.localizedDescription ?? "GPU command buffer did not complete")
                }
                let wall = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - wallStart) / 1e6
                return SceneFrameTiming(
                    cpuMilliseconds: cpu, gpuMilliseconds: (commands.gpuEndTime - commands.gpuStartTime) * 1000,
                    wallMilliseconds: wall)
            }
            timings.append(timing)
        }
        return SceneBenchmarkResult(frames: timings, deviceName: renderer.device.name)
    }
    /// Tightly packed, straight-alpha RGBA8, with row zero at the top.
    public func readRGBA() -> Data {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return data
    }
    public func pngData() throws -> Data {
        let data = NSMutableData()
        guard let provider = CGDataProvider(data: readRGBA() as CFData),
            let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
            let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else {
            throw KabeError.ioError("Could not create PNG destination")
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw KabeError.ioError("PNG encoding failed") }
        return data as Data
    }
    public func writePNG(to url: URL) throws { try pngData().write(to: url, options: .atomic) }
}
