import AVFoundation
import Foundation
import KabeCore

public enum SceneSoundPlaybackMode: Equatable, Sendable {
    case loop
    case random(minimumInterval: TimeInterval, maximumInterval: TimeInterval)
    case single
}

public typealias SoundPlaybackMode = SceneSoundPlaybackMode

public enum SceneSoundEngineState: Equatable, Sendable {
    case stopped
    case playing
    case paused
    case failed(String)
}

public struct SceneSoundTrackInfo: Equatable, Sendable {
    public var id: String
    public var mode: SceneSoundPlaybackMode
    public var volume: Float
    public var sampleRate: Double
    public var channelCount: Int
    public var frameCount: Int

    public init(
        id: String,
        mode: SceneSoundPlaybackMode,
        volume: Float,
        sampleRate: Double,
        channelCount: Int,
        frameCount: Int
    ) {
        self.id = id
        self.mode = mode
        self.volume = volume
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
    }
}

public final class SceneSoundEngine: @unchecked Sendable {
    private static let maxInMemoryFrames: AVAudioFramePosition = 512_000

    private final class Track {
        let id: String
        let buffer: AVAudioPCMBuffer?
        let file: AVAudioFile?
        let ownedTemporaryURL: URL?
        let format: AVAudioFormat
        let frameCount: Int
        let player: AVAudioPlayerNode
        var mode: SceneSoundPlaybackMode
        var volume: Float
        var randomTimer: DispatchSourceTimer?
        var schedulingGeneration: UInt64 = 0

        init(
            id: String,
            buffer: AVAudioPCMBuffer?,
            file: AVAudioFile?,
            ownedTemporaryURL: URL?,
            format: AVAudioFormat,
            frameCount: Int,
            mode: SceneSoundPlaybackMode,
            volume: Float
        ) {
            self.id = id
            self.buffer = buffer
            self.file = file
            self.ownedTemporaryURL = ownedTemporaryURL
            self.format = format
            self.frameCount = frameCount
            self.mode = mode
            self.volume = volume
            self.player = AVAudioPlayerNode()
        }

        deinit {
            if let ownedTemporaryURL {
                try? FileManager.default.removeItem(at: ownedTemporaryURL)
            }
        }
    }

    private let lock = NSLock()
    private let playbackQueue = DispatchQueue(label: "dev.kabe.scene-sound", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private var tracks: [String: Track] = [:]
    private var state: SceneSoundEngineState = .stopped
    private var masterVolumeStorage: Float = 1
    private var mutedStorage = false
    private var stateHandler: (@Sendable (SceneSoundEngineState) -> Void)?

    public init() {}

    deinit {
        for track in tracks.values {
            track.randomTimer?.cancel()
            track.player.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
    }

    public var currentState: SceneSoundEngineState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    public var isEngineRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return engine.isRunning
    }

    public var masterVolume: Float {
        get {
            lock.lock()
            defer { lock.unlock() }
            return masterVolumeStorage
        }
        set {
            lock.lock()
            masterVolumeStorage = newValue.clamped(to: 0...1)
            applyVolumesLocked()
            lock.unlock()
        }
    }

    public var isMuted: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return mutedStorage
        }
        set {
            lock.lock()
            mutedStorage = newValue
            applyVolumesLocked()
            lock.unlock()
        }
    }

    public var trackInfos: [SceneSoundTrackInfo] {
        lock.lock()
        defer { lock.unlock() }
        return tracks.values.map {
            SceneSoundTrackInfo(
                id: $0.id,
                mode: $0.mode,
                volume: $0.volume,
                sampleRate: $0.format.sampleRate,
                channelCount: Int($0.format.channelCount),
                frameCount: $0.frameCount
            )
        }.sorted { $0.id < $1.id }
    }

    public func setStateHandler(_ handler: (@Sendable (SceneSoundEngineState) -> Void)?) {
        lock.lock()
        stateHandler = handler
        lock.unlock()
    }

    public func loadTrack(
        id: String,
        fileURL: URL,
        mode: SceneSoundPlaybackMode = .single,
        volume: Float = 1
    ) throws {
        try loadTrackInternal(id: id, fileURL: fileURL, ownedTemporaryURL: nil, mode: mode, volume: volume)
    }

    public func loadTrack(
        id: String,
        data: Data,
        fileExtension: String = "wav",
        mode: SceneSoundPlaybackMode = .single,
        volume: Float = 1
    ) throws {
        let sanitizedExtension = fileExtension.isEmpty ? "wav" : fileExtension
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("KabeSound-\(UUID().uuidString)")
            .appendingPathExtension(sanitizedExtension)
        do {
            try data.write(to: temporaryURL, options: .atomic)
            try loadTrackInternal(id: id, fileURL: temporaryURL, ownedTemporaryURL: temporaryURL, mode: mode, volume: volume)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    private func loadTrackInternal(
        id: String,
        fileURL: URL,
        ownedTemporaryURL: URL?,
        mode: SceneSoundPlaybackMode,
        volume: Float
    ) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw KabeError.fileNotFound(fileURL.path)
        }
        let audioFile = try AVAudioFile(forReading: fileURL)
        guard audioFile.length > 0 else {
            throw KabeError.invalidFormat("Audio file has no frames: \(fileURL.path)")
        }
        guard audioFile.length <= Int64(AVAudioFrameCount.max) else {
            throw KabeError.resourceLimitExceeded("Audio file is too large: \(fileURL.path)")
        }
        if audioFile.length <= Self.maxInMemoryFrames {
            let buffer = try SceneSoundEngine.decodeAudioFile(audioFile, path: fileURL.path)
            if let ownedTemporaryURL {
                try? FileManager.default.removeItem(at: ownedTemporaryURL)
            }
            try installTrack(
                id: id,
                buffer: buffer,
                file: nil,
                ownedTemporaryURL: nil,
                format: buffer.format,
                frameCount: Int(buffer.frameLength),
                mode: mode,
                volume: volume)
        } else {
            // Stream long background music/ambience directly from AVAudioFile instead of decoding
            // hundreds of megabytes of uncompressed PCM into RAM.
            try installTrack(
                id: id,
                buffer: nil,
                file: audioFile,
                ownedTemporaryURL: ownedTemporaryURL,
                format: audioFile.processingFormat,
                frameCount: Int(audioFile.length),
                mode: mode,
                volume: volume)
        }
    }

    public func unloadTrack(id: String) {
        lock.lock()
        let removed = tracks.removeValue(forKey: id)
        if let removed {
            removed.randomTimer?.cancel()
            removed.randomTimer = nil
            removed.schedulingGeneration &+= 1
        }
        let shouldStopEngine = tracks.isEmpty && engine.isRunning
        if shouldStopEngine {
            updateStateLocked(.stopped)
        }
        lock.unlock()

        if let removed {
            removed.player.stop()
            engine.detach(removed.player)
        }
        if shouldStopEngine {
            engine.stop()
        }
    }

    public func play() throws {
        lock.lock()
        do {
            try startEngineLocked()
            for track in tracks.values {
                scheduleTrackLocked(track)
            }
            updateStateLocked(.playing)
            lock.unlock()
        } catch {
            updateStateLocked(.failed(error.localizedDescription))
            lock.unlock()
            throw error
        }
    }

    public func playTrack(id: String) throws {
        lock.lock()
        guard let track = tracks[id] else {
            lock.unlock()
            throw KabeError.fileNotFound("sound track \(id)")
        }
        do {
            try startEngineLocked()
            scheduleTrackLocked(track)
            updateStateLocked(.playing)
            lock.unlock()
        } catch {
            updateStateLocked(.failed(error.localizedDescription))
            lock.unlock()
            throw error
        }
    }

    public func resume() throws {
        try play()
    }

    public func pause() {
        suspendPlayback(finalState: .paused)
    }

    public func stop() {
        suspendPlayback(finalState: .stopped)
    }

    public func setVolume(_ volume: Float, forTrack id: String) {
        lock.lock()
        if let track = tracks[id] {
            track.volume = volume.clamped(to: 0...1)
            applyVolumesLocked()
        }
        lock.unlock()
    }

    public func volume(forTrack id: String) -> Float? {
        lock.lock()
        defer { lock.unlock() }
        return tracks[id]?.volume
    }

    private func installTrack(
        id: String,
        buffer: AVAudioPCMBuffer?,
        file: AVAudioFile?,
        ownedTemporaryURL: URL?,
        format: AVAudioFormat,
        frameCount: Int,
        mode: SceneSoundPlaybackMode,
        volume: Float
    ) throws {
        lock.lock()
        let existing = tracks.removeValue(forKey: id)
        if let existing {
            existing.randomTimer?.cancel()
            existing.randomTimer = nil
            existing.schedulingGeneration &+= 1
        }
        lock.unlock()

        if let existing {
            existing.player.stop()
            engine.detach(existing.player)
        }

        lock.lock()
        let track = Track(
            id: id,
            buffer: buffer,
            file: file,
            ownedTemporaryURL: ownedTemporaryURL,
            format: format,
            frameCount: frameCount,
            mode: mode,
            volume: volume.clamped(to: 0...1))
        engine.attach(track.player)
        engine.connect(track.player, to: engine.mainMixerNode, format: format)
        tracks[id] = track
        applyVolumesLocked()
        if state == .playing {
            do {
                try startEngineLocked()
                scheduleTrackLocked(track)
            } catch {
                updateStateLocked(.failed(error.localizedDescription))
                lock.unlock()
                throw error
            }
        }
        lock.unlock()
    }

    private static func decodeAudioFile(_ audioFile: AVAudioFile, path: String) throws -> AVAudioPCMBuffer {
        let capacity = AVAudioFrameCount(audioFile.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: capacity) else {
            throw KabeError.invalidFormat("Unable to allocate audio buffer for \(path)")
        }
        try audioFile.read(into: buffer)
        guard buffer.frameLength > 0 else {
            throw KabeError.invalidFormat("Audio file decoded to zero frames: \(path)")
        }
        return buffer
    }

    private func startEngineLocked() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        applyVolumesLocked()
    }

    private func scheduleTrackLocked(_ track: Track) {
        track.randomTimer?.cancel()
        track.randomTimer = nil
        track.player.stop()
        track.schedulingGeneration &+= 1
        switch track.mode {
        case .loop:
            if let buffer = track.buffer {
                track.player.scheduleBuffer(buffer, at: nil, options: .loops)
                track.player.play()
            } else {
                scheduleOneShotLocked(track, generation: track.schedulingGeneration)
            }
        case .single:
            scheduleOneShotLocked(track, generation: track.schedulingGeneration)
        case .random:
            scheduleOneShotLocked(track, generation: track.schedulingGeneration)
        }
    }

    private func scheduleOneShotLocked(_ track: Track, generation: UInt64) {
        let id = track.id
        let queue = playbackQueue
        if let buffer = track.buffer {
            track.player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                queue.async { [weak self] in
                    self?.trackDidFinish(id: id, generation: generation)
                }
            }
        } else if let file = track.file {
            track.player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                queue.async { [weak self] in
                    self?.trackDidFinish(id: id, generation: generation)
                }
            }
        }
        track.player.play()
    }

    private func trackDidFinish(id: String, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard state == .playing, let track = tracks[id], track.schedulingGeneration == generation else { return }
        if case .loop = track.mode, track.file != nil, engine.isRunning {
            scheduleOneShotLocked(track, generation: generation)
            return
        }
        guard case let .random(minimumInterval, maximumInterval) = track.mode else { return }

        let lower = max(0, minimumInterval)
        let upper = max(lower, maximumInterval)
        let interval = upper == lower ? lower : Double.random(in: lower...upper)
        let timer = DispatchSource.makeTimerSource(queue: playbackQueue)
        timer.schedule(deadline: .now() + interval)
        timer.setEventHandler { [weak self] in
            self?.playRandomTrack(id: id)
        }
        track.randomTimer = timer
        timer.resume()
    }

    private func playRandomTrack(id: String) {
        lock.lock()
        defer { lock.unlock() }
        guard state == .playing, let track = tracks[id], engine.isRunning else { return }
        track.randomTimer = nil
        track.player.stop()
        track.schedulingGeneration &+= 1
        scheduleOneShotLocked(track, generation: track.schedulingGeneration)
    }

    private func suspendPlayback(finalState: SceneSoundEngineState) {
        lock.lock()
        let players: [AVAudioPlayerNode] = tracks.values.map { track in
            track.randomTimer?.cancel()
            track.randomTimer = nil
            track.schedulingGeneration &+= 1
            return track.player
        }
        let wasRunning = engine.isRunning
        updateStateLocked(finalState)
        lock.unlock()

        // Stop players and AVAudioEngine outside `lock` so synchronous CoreAudio completion
        // callbacks can never deadlock against `lock`.
        for player in players {
            player.stop()
        }
        if wasRunning {
            engine.stop()
        }
    }

    private func applyVolumesLocked() {
        for track in tracks.values {
            track.player.volume = track.volume
        }
        engine.mainMixerNode.outputVolume = mutedStorage ? 0 : masterVolumeStorage
    }

    private func updateStateLocked(_ newState: SceneSoundEngineState) {
        state = newState
        let handler = stateHandler
        playbackQueue.async {
            handler?(newState)
        }
    }
}

private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
