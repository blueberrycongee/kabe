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

    public init(from decoder: Decoder) throws {
        if let singleValue = try? decoder.singleValueContainer() {
            if let value = try? singleValue.decode(Bool.self) {
                self = .bool(value)
                return
            }
            if let value = try? singleValue.decode(Double.self) {
                self = .number(value)
                return
            }
            if let value = try? singleValue.decode(String.self) {
                self = .string(value)
                return
            }
        }

        let container = try decoder.container(keyedBy: UserPropertyValueCodingKey.self)
        if let value = try? container.decodeIfPresent(Bool.self, forKey: UserPropertyValueCodingKey("bool")) {
            self = .bool(value)
            return
        }
        if let value = try? container.decodeIfPresent(Double.self, forKey: UserPropertyValueCodingKey("number")) {
            self = .number(value)
            return
        }
        if let value = try? container.decodeIfPresent(String.self, forKey: UserPropertyValueCodingKey("string")) {
            self = .string(value)
            return
        }
        if let color = try? container.nestedContainer(keyedBy: UserPropertyValueCodingKey.self, forKey: UserPropertyValueCodingKey("color")),
           let red = try color.decodeIfPresent(Double.self, forKey: UserPropertyValueCodingKey("r")),
           let green = try color.decodeIfPresent(Double.self, forKey: UserPropertyValueCodingKey("g")),
           let blue = try color.decodeIfPresent(Double.self, forKey: UserPropertyValueCodingKey("b")) {
            self = .color(r: red, g: green, b: blue)
            return
        }

        if let legacyBool = try? container.nestedContainer(keyedBy: UserPropertyValueCodingKey.self, forKey: UserPropertyValueCodingKey("bool")),
           let value = try legacyBool.decodeIfPresent(Bool.self, forKey: UserPropertyValueCodingKey("_0")) {
            self = .bool(value)
            return
        }
        if let legacyNumber = try? container.nestedContainer(keyedBy: UserPropertyValueCodingKey.self, forKey: UserPropertyValueCodingKey("number")),
           let value = try legacyNumber.decodeIfPresent(Double.self, forKey: UserPropertyValueCodingKey("_0")) {
            self = .number(value)
            return
        }
        if let legacyString = try? container.nestedContainer(keyedBy: UserPropertyValueCodingKey.self, forKey: UserPropertyValueCodingKey("string")),
           let value = try legacyString.decodeIfPresent(String.self, forKey: UserPropertyValueCodingKey("_0")) {
            self = .string(value)
            return
        }

        throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid user property value")
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: UserPropertyValueCodingKey.self)
        switch self {
        case .bool(let value):
            try container.encode(value, forKey: UserPropertyValueCodingKey("bool"))
        case .number(let value):
            try container.encode(value, forKey: UserPropertyValueCodingKey("number"))
        case .string(let value):
            try container.encode(value, forKey: UserPropertyValueCodingKey("string"))
        case .color(let red, let green, let blue):
            var color = container.nestedContainer(keyedBy: UserPropertyValueCodingKey.self, forKey: UserPropertyValueCodingKey("color"))
            try color.encode(red, forKey: UserPropertyValueCodingKey("r"))
            try color.encode(green, forKey: UserPropertyValueCodingKey("g"))
            try color.encode(blue, forKey: UserPropertyValueCodingKey("b"))
        }
    }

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

private struct UserPropertyValueCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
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
    case pausedByFocusedApp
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
    public var focusedAppAction: PauseBehavior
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
        focusedAppAction: .pause,
        muteWhenOtherAudioPlays: true,
        resolutionScale: 1.0
    )

    public init(
        targetFPS: Int = 60,
        batteryFPS: Int = 30,
        lowPowerModeAction: PauseBehavior = .pause,
        fullscreenAction: PauseBehavior = .pause,
        occludedDesktopAction: PauseBehavior = .pause,
        focusedAppAction: PauseBehavior = .pause,
        muteWhenOtherAudioPlays: Bool = true,
        resolutionScale: Float = 1.0
    ) {
        self.targetFPS = targetFPS
        self.batteryFPS = batteryFPS
        self.lowPowerModeAction = lowPowerModeAction
        self.fullscreenAction = fullscreenAction
        self.occludedDesktopAction = occludedDesktopAction
        self.focusedAppAction = focusedAppAction
        self.muteWhenOtherAudioPlays = muteWhenOtherAudioPlays
        self.resolutionScale = resolutionScale
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            targetFPS: try container.decodeIfPresent(Int.self, forKey: .targetFPS) ?? 60,
            batteryFPS: try container.decodeIfPresent(Int.self, forKey: .batteryFPS) ?? 30,
            lowPowerModeAction: try container.decodeIfPresent(PauseBehavior.self, forKey: .lowPowerModeAction) ?? .pause,
            fullscreenAction: try container.decodeIfPresent(PauseBehavior.self, forKey: .fullscreenAction) ?? .pause,
            occludedDesktopAction: try container.decodeIfPresent(PauseBehavior.self, forKey: .occludedDesktopAction) ?? .pause,
            focusedAppAction: try container.decodeIfPresent(PauseBehavior.self, forKey: .focusedAppAction) ?? .pause,
            muteWhenOtherAudioPlays: try container.decodeIfPresent(Bool.self, forKey: .muteWhenOtherAudioPlays) ?? true,
            resolutionScale: try container.decodeIfPresent(Float.self, forKey: .resolutionScale) ?? 1.0
        )
    }
}

public struct WallpaperPlaylistConfig: Codable, Sendable, Equatable {
    public static let allowedIntervalMinutes: [Int] = [5, 15, 30, 60]
    public static let `default` = WallpaperPlaylistConfig()

    public var enabled: Bool
    public var intervalMinutes: Int
    public var shuffle: Bool
    public var favoritesOnly: Bool

    public init(
        enabled: Bool = false,
        intervalMinutes: Int = 30,
        shuffle: Bool = false,
        favoritesOnly: Bool = false
    ) {
        self.enabled = enabled
        self.intervalMinutes = Self.normalizedIntervalMinutes(intervalMinutes)
        self.shuffle = shuffle
        self.favoritesOnly = favoritesOnly
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            intervalMinutes: try container.decodeIfPresent(Int.self, forKey: .intervalMinutes) ?? 30,
            shuffle: try container.decodeIfPresent(Bool.self, forKey: .shuffle) ?? false,
            favoritesOnly: try container.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? false
        )
    }

    public static func normalizedIntervalMinutes(_ minutes: Int) -> Int {
        allowedIntervalMinutes.min(by: { abs($0 - minutes) < abs($1 - minutes) }) ?? 30
    }

    public mutating func setIntervalMinutes(_ minutes: Int) {
        intervalMinutes = Self.normalizedIntervalMinutes(minutes)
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
