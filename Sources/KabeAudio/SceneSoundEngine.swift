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
    private final class Track {
        let id: String
        let buffer: AVAudioPCMBuffer
        let player: AVAudioPlayerNode
        var mode: SceneSoundPlaybackMode
        var volume: Float
        var randomTimer: DispatchSourceTimer?
        var schedulingGeneration: UInt64 = 0

        init(id: String, buffer: AVAudioPCMBuffer, mode: SceneSoundPlaybackMode, volume: Float) {
            self.id = id
            self.buffer = buffer
            self.mode = mode
            self.volume = volume
            self.player = AVAudioPlayerNode()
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
                sampleRate: $0.buffer.format.sampleRate,
                channelCount: Int($0.buffer.format.channelCount),
                frameCount: Int($0.buffer.frameLength)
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
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw KabeError.fileNotFound(fileURL.path)
        }
        let buffer = try SceneSoundEngine.decodeAudioFile(at: fileURL)
        try installTrack(id: id, buffer: buffer, mode: mode, volume: volume)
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
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            try loadTrack(id: id, fileURL: temporaryURL, mode: mode, volume: volume)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    public func unloadTrack(id: String) {
        lock.lock()
        if let track = tracks.removeValue(forKey: id) {
            track.randomTimer?.cancel()
            track.player.stop()
            engine.detach(track.player)
        }
        if tracks.isEmpty, engine.isRunning {
            engine.stop()
            updateStateLocked(.stopped)
        }
        lock.unlock()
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
        lock.lock()
        suspendPlaybackLocked(finalState: .paused)
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        suspendPlaybackLocked(finalState: .stopped)
        lock.unlock()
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

    private func installTrack(id: String, buffer: AVAudioPCMBuffer, mode: SceneSoundPlaybackMode, volume: Float) throws {
        lock.lock()
        if let existing = tracks.removeValue(forKey: id) {
            existing.randomTimer?.cancel()
            existing.player.stop()
            engine.detach(existing.player)
        }
        let track = Track(id: id, buffer: buffer, mode: mode, volume: volume.clamped(to: 0...1))
        engine.attach(track.player)
        engine.connect(track.player, to: engine.mainMixerNode, format: buffer.format)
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

    private static func decodeAudioFile(at url: URL) throws -> AVAudioPCMBuffer {
        let audioFile = try AVAudioFile(forReading: url)
        guard audioFile.length > 0 else {
            throw KabeError.invalidFormat("Audio file has no frames: \(url.path)")
        }
        guard audioFile.length <= Int64(AVAudioFrameCount.max) else {
            throw KabeError.resourceLimitExceeded("Audio file is too large: \(url.path)")
        }
        let capacity = AVAudioFrameCount(audioFile.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: capacity) else {
            throw KabeError.invalidFormat("Unable to allocate audio buffer for \(url.path)")
        }
        try audioFile.read(into: buffer)
        guard buffer.frameLength > 0 else {
            throw KabeError.invalidFormat("Audio file decoded to zero frames: \(url.path)")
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
            track.player.scheduleBuffer(track.buffer, at: nil, options: .loops)
            track.player.play()
        case .single:
            scheduleOneShotLocked(track, generation: track.schedulingGeneration)
        case .random:
            scheduleOneShotLocked(track, generation: track.schedulingGeneration)
        }
    }

    private func scheduleOneShotLocked(_ track: Track, generation: UInt64) {
        let id = track.id
        track.player.scheduleBuffer(track.buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.trackDidFinish(id: id, generation: generation)
        }
        track.player.play()
    }

    private func trackDidFinish(id: String, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard state == .playing, let track = tracks[id], track.schedulingGeneration == generation else { return }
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

    private func suspendPlaybackLocked(finalState: SceneSoundEngineState) {
        for track in tracks.values {
            track.randomTimer?.cancel()
            track.randomTimer = nil
            track.schedulingGeneration &+= 1
            track.player.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
        updateStateLocked(finalState)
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
