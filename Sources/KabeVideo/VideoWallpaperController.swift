import Foundation
import KabeCore

public enum VideoWallpaperBackend: String, Sendable, Equatable {
    case avFoundation
    case ffmpeg
}

public final class VideoWallpaperController: @unchecked Sendable {
    private let lock = NSLock()
    private var configurationStorage: VideoPlaybackConfig
    private var activeSource: (any VideoFrameSource)?
    private var backendStorage: VideoWallpaperBackend?
    private var frameHandler: (@Sendable (VideoFrame) -> Void)?
    private var avPlayer: AVVideoWallpaperPlayer
    private var ffmpegDecoder: FFmpegVideoDecoder

    public init(
        configuration: VideoPlaybackConfig = VideoPlaybackConfig(),
        ffmpegPath: String? = nil
    ) {
        configurationStorage = configuration
        avPlayer = AVVideoWallpaperPlayer(configuration: configuration)
        ffmpegDecoder = FFmpegVideoDecoder(configuration: configuration, ffmpegPath: ffmpegPath)
    }

    public var configuration: VideoPlaybackConfig {
        lock.lock()
        defer { lock.unlock() }
        return configurationStorage
    }

    public var backend: VideoWallpaperBackend? {
        lock.lock()
        defer { lock.unlock() }
        return backendStorage
    }

    public var state: VideoPlayerState {
        lock.lock()
        let state = activeSource?.state ?? .idle
        lock.unlock()
        return state
    }

    public var latestFrame: VideoFrame? {
        lock.lock()
        let frame = activeSource?.latestFrame
        lock.unlock()
        return frame
    }

    public var duration: TimeInterval {
        lock.lock()
        let source = activeSource
        lock.unlock()
        return source?.duration ?? 0
    }

    public var currentTime: TimeInterval {
        lock.lock()
        let source = activeSource
        lock.unlock()
        return source?.currentTime ?? 0
    }

    public var isPlaying: Bool {
        lock.lock()
        let source = activeSource
        lock.unlock()
        return source?.isPlaying ?? false
    }

    public var playbackRate: Float {
        get {
            lock.lock()
            let source = activeSource
            let fallback = configurationStorage.playbackRate
            lock.unlock()
            return source?.playbackRate ?? fallback
        }
        set {
            lock.lock()
            configurationStorage.playbackRate = newValue
            let source = activeSource
            lock.unlock()
            source?.playbackRate = newValue
        }
    }

    public var volume: Float {
        get {
            lock.lock()
            let source = activeSource
            let fallback = configurationStorage.volume
            lock.unlock()
            return source?.volume ?? fallback
        }
        set {
            let clamped = min(max(newValue, 0), 1)
            lock.lock()
            configurationStorage.volume = clamped
            let source = activeSource
            lock.unlock()
            source?.volume = clamped
        }
    }

    public var activeVideoFrameSource: (any VideoFrameSource)? {
        lock.lock()
        defer { lock.unlock() }
        return activeSource
    }

    public var onFrame: (@Sendable (VideoFrame) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return frameHandler
        }
        set {
            lock.lock()
            frameHandler = newValue
            avPlayer.onFrame = newValue
            ffmpegDecoder.onFrame = newValue
            lock.unlock()
        }
    }

    public func updateConfiguration(_ configuration: VideoPlaybackConfig) {
        lock.lock()
        configurationStorage = configuration
        avPlayer.updateConfiguration(configuration)
        ffmpegDecoder.updateConfiguration(configuration)
        lock.unlock()
    }

    public func load(url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw KabeError.fileNotFound(url.path)
        }
        stopActiveSource()
        let preferredBackend = preferredBackend(for: url)
        if preferredBackend == .avFoundation {
            try loadWithAVFoundation(url: url, fallbackToFFmpeg: true)
        } else {
            try loadWithFFmpeg(url: url, fallbackToAVFoundation: true)
        }
    }

    public func load(data: Data, fileExtension: String) throws {
        stopActiveSource()
        let ext = fileExtension.lowercased()
        if prefersFFmpeg(extension: ext, codecName: nil) {
            try loadDataWithFFmpeg(data, fileExtension: ext, fallbackToAVFoundation: true)
        } else {
            try loadDataWithAVFoundation(data, fileExtension: ext, fallbackToFFmpeg: true)
        }
    }

    public func play() throws {
        lock.lock()
        let source = activeSource
        lock.unlock()
        guard let source else {
            throw KabeError.invalidFormat("No video is loaded")
        }
        try source.play()
    }

    public func pause() {
        lock.lock()
        let source = activeSource
        lock.unlock()
        source?.pause()
    }

    public func resume() throws {
        try play()
    }

    public func stop() {
        stopActiveSource()
    }

    public func seek(to seconds: TimeInterval) {
        lock.lock()
        let source = activeSource
        lock.unlock()
        source?.seek(to: seconds)
    }

    private func loadWithAVFoundation(url: URL, fallbackToFFmpeg: Bool) throws {
        do {
            avPlayer.updateConfiguration(configuration)
            avPlayer.onFrame = frameHandler
            try avPlayer.load(url: url)
            lock.lock()
            activeSource = avPlayer
            backendStorage = .avFoundation
            lock.unlock()
        } catch {
            guard fallbackToFFmpeg else { throw error }
            try loadWithFFmpeg(url: url, fallbackToAVFoundation: false)
        }
    }

    private func loadWithFFmpeg(url: URL, fallbackToAVFoundation: Bool) throws {
        do {
            ffmpegDecoder.updateConfiguration(configuration)
            ffmpegDecoder.onFrame = frameHandler
            try ffmpegDecoder.load(url: url)
            lock.lock()
            activeSource = ffmpegDecoder
            backendStorage = .ffmpeg
            lock.unlock()
        } catch {
            guard fallbackToAVFoundation else { throw error }
            try loadWithAVFoundation(url: url, fallbackToFFmpeg: false)
        }
    }

    private func loadDataWithAVFoundation(_ data: Data, fileExtension: String, fallbackToFFmpeg: Bool) throws {
        do {
            avPlayer.updateConfiguration(configuration)
            avPlayer.onFrame = frameHandler
            try avPlayer.load(data: data, fileExtension: fileExtension)
            lock.lock()
            activeSource = avPlayer
            backendStorage = .avFoundation
            lock.unlock()
        } catch {
            guard fallbackToFFmpeg else { throw error }
            try loadDataWithFFmpeg(data, fileExtension: fileExtension, fallbackToAVFoundation: false)
        }
    }

    private func loadDataWithFFmpeg(_ data: Data, fileExtension: String, fallbackToAVFoundation: Bool) throws {
        do {
            ffmpegDecoder.updateConfiguration(configuration)
            ffmpegDecoder.onFrame = frameHandler
            try ffmpegDecoder.load(data: data, fileExtension: fileExtension)
            lock.lock()
            activeSource = ffmpegDecoder
            backendStorage = .ffmpeg
            lock.unlock()
        } catch {
            guard fallbackToAVFoundation else { throw error }
            try loadDataWithAVFoundation(data, fileExtension: fileExtension, fallbackToFFmpeg: false)
        }
    }

    private func preferredBackend(for url: URL) -> VideoWallpaperBackend {
        let ext = url.pathExtension.lowercased()
        var codecName: String?
        if ext == "webm" || ext == "mkv" {
            return .ffmpeg
        }
        if let probe = try? FFmpegVideoDecoder.probeStreamInfo(at: url) {
            codecName = probe.codecName.lowercased()
        }
        if prefersFFmpeg(extension: ext, codecName: codecName) {
            return .ffmpeg
        }
        return .avFoundation
    }

    private func prefersFFmpeg(extension ext: String, codecName: String?) -> Bool {
        if ext == "webm" || ext == "mkv" {
            return true
        }
        guard let codecName else {
            return !(ext == "mp4" || ext == "mov" || ext == "m4v")
        }
        let avFoundationCodecs = ["h264", "hevc", "h265", "prores", "av1", "mpeg4", "mpeg2video"]
        return !avFoundationCodecs.contains(codecName)
    }

    private func stopActiveSource() {
        lock.lock()
        let source = activeSource
        activeSource = nil
        backendStorage = nil
        lock.unlock()
        source?.stop()
    }
}
