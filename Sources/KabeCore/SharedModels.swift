import Foundation
import simd

public enum WallpaperType: String, Codable, Sendable, Equatable {
    case scene
    case video
    case web
    case application
    case unknown

    public init(rawCaseInsensitive: String) {
        switch rawCaseInsensitive.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "scene": self = .scene
        case "video": self = .video
        case "web": self = .web
        case "application": self = .application
        default: self = .unknown
        }
    }
}

public enum UserPropertyValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case number(Double)
    case color(r: Double, g: Double, b: Double)
    case string(String)

    public var colorSIMD: SIMD3<Float>? {
        guard case let .color(r, g, b) = self else { return nil }
        return SIMD3<Float>(Float(r), Float(g), Float(b))
    }

    public static func parseColorString(_ raw: String) -> UserPropertyValue? {
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        guard parts.count >= 3 else { return nil }
        return .color(r: parts[0], g: parts[1], b: parts[2])
    }
}

public struct AudioSpectrumSnapshot: Sendable, Equatable {
    public var left16: [Float]
    public var right16: [Float]
    public var left32: [Float]
    public var right32: [Float]
    public var left64: [Float]
    public var right64: [Float]
    public var rmsLeft: Float
    public var rmsRight: Float
    public var peak: Float
    public var timestamp: TimeInterval

    public static let silent = AudioSpectrumSnapshot(
        left16: Array(repeating: 0, count: 16),
        right16: Array(repeating: 0, count: 16),
        left32: Array(repeating: 0, count: 32),
        right32: Array(repeating: 0, count: 32),
        left64: Array(repeating: 0, count: 64),
        right64: Array(repeating: 0, count: 64),
        rmsLeft: 0,
        rmsRight: 0,
        peak: 0,
        timestamp: 0
    )

    public init(
        left16: [Float],
        right16: [Float],
        left32: [Float],
        right32: [Float],
        left64: [Float],
        right64: [Float],
        rmsLeft: Float,
        rmsRight: Float,
        peak: Float,
        timestamp: TimeInterval
    ) {
        self.left16 = left16
        self.right16 = right16
        self.left32 = left32
        self.right32 = right32
        self.left64 = left64
        self.right64 = right64
        self.rmsLeft = rmsLeft
        self.rmsRight = rmsRight
        self.peak = peak
        self.timestamp = timestamp
    }
}

public enum PlaybackState: String, Codable, Sendable, Equatable {
    case playing
    case pausedByUser
    case pausedByFullscreen
    case pausedByOcclusion
    case pausedByBattery
    case pausedByLockScreen
    case stopped
}

public struct PowerPolicy: Codable, Sendable, Equatable {
    public var targetFPS: Int
    public var batteryFPS: Int
    public var lowPowerModeAction: PauseBehavior
    public var fullscreenAction: PauseBehavior
    public var occludedDesktopAction: PauseBehavior
    public var muteWhenOtherAudioPlays: Bool
    public var resolutionScale: Float

    public enum PauseBehavior: String, Codable, Sendable, Equatable {
        case keepRunning
        case throttleFPS
        case pause
    }

    public static let balanced = PowerPolicy(
        targetFPS: 60,
        batteryFPS: 30,
        lowPowerModeAction: .pause,
        fullscreenAction: .pause,
        occludedDesktopAction: .pause,
        muteWhenOtherAudioPlays: true,
        resolutionScale: 1.0
    )

    public init(
        targetFPS: Int = 60,
        batteryFPS: Int = 30,
        lowPowerModeAction: PauseBehavior = .pause,
        fullscreenAction: PauseBehavior = .pause,
        occludedDesktopAction: PauseBehavior = .pause,
        muteWhenOtherAudioPlays: Bool = true,
        resolutionScale: Float = 1.0
    ) {
        self.targetFPS = targetFPS
        self.batteryFPS = batteryFPS
        self.lowPowerModeAction = lowPowerModeAction
        self.fullscreenAction = fullscreenAction
        self.occludedDesktopAction = occludedDesktopAction
        self.muteWhenOtherAudioPlays = muteWhenOtherAudioPlays
        self.resolutionScale = resolutionScale
    }
}

public struct PerformanceMetrics: Sendable, Equatable {
    public var fps: Double
    public var frameTimeMsP50: Double
    public var frameTimeMsP95: Double
    public var cpuUsagePercent: Double
    public var memoryMB: Double
    public var activePlaybackState: PlaybackState

    public static let zero = PerformanceMetrics(
        fps: 0,
        frameTimeMsP50: 0,
        frameTimeMsP95: 0,
        cpuUsagePercent: 0,
        memoryMB: 0,
        activePlaybackState: .stopped
    )

    public init(
        fps: Double,
        frameTimeMsP50: Double,
        frameTimeMsP95: Double,
        cpuUsagePercent: Double,
        memoryMB: Double,
        activePlaybackState: PlaybackState
    ) {
        self.fps = fps
        self.frameTimeMsP50 = frameTimeMsP50
        self.frameTimeMsP95 = frameTimeMsP95
        self.cpuUsagePercent = cpuUsagePercent
        self.memoryMB = memoryMB
        self.activePlaybackState = activePlaybackState
    }
}
