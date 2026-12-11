@preconcurrency import AVFoundation
import CoreVideo
import Foundation
import KabeCore
import QuartzCore

public final class AVVideoWallpaperPlayer: VideoFrameSource, @unchecked Sendable {
    private typealias ItemOutput = (item: AVPlayerItem, output: AVPlayerItemVideoOutput)

    private let lock = NSLock()
    private let frameQueue = DispatchQueue(label: "dev.kabe.video.avframes", qos: .userInitiated)
    private let textureConverter: MetalTextureConverter?

    private var configurationStorage: VideoPlaybackConfig
    private var stateStorage: VideoPlayerState = .idle
    private var frameHandler: (@Sendable (VideoFrame) -> Void)?
    private var latestFrameStorage: VideoFrame?
    private var cachedDurationStorage: TimeInterval = 0

    private var player: AVQueuePlayer?
    private var playerLooper: AVPlayerLooper?
    private var outputsByItem: [ObjectIdentifier: ItemOutput] = [:]
    private var frameTimer: DispatchSourceTimer?
    private var currentItemObservation: NSKeyValueObservation?
    private var loopingItemsObservation: NSKeyValueObservation?
    private var itemEndObserver: NSObjectProtocol?
    private var resourceLoaderDelegate: InMemoryAssetResourceLoaderDelegate?
    private var resourceLoaderQueue: DispatchQueue?
    private var temporaryAssetURL: URL?

    public init(
        configuration: VideoPlaybackConfig = VideoPlaybackConfig(),
        textureConverter: MetalTextureConverter? = nil
    ) {
        configurationStorage = configuration
        if let textureConverter {
            self.textureConverter = textureConverter
        } else {
            self.textureConverter = try? MetalTextureConverter()
        }
    }

    deinit {
        frameTimer?.cancel()
        if let itemEndObserver {
            NotificationCenter.default.removeObserver(itemEndObserver)
        }
        currentItemObservation?.invalidate()
        loopingItemsObservation?.invalidate()
        player?.pause()
        if let temporaryAssetURL {
            try? FileManager.default.removeItem(at: temporaryAssetURL)
        }
    }

    public var configuration: VideoPlaybackConfig {
        lock.lock()
        defer { lock.unlock() }
        return configurationStorage
    }

    public var state: VideoPlayerState {
        lock.lock()
        defer { lock.unlock() }
        return stateStorage
    }

    public var latestFrame: VideoFrame? {
        lock.lock()
        defer { lock.unlock() }
        return latestFrameStorage
    }

    public var duration: TimeInterval {
        lock.lock()
        let item = player?.currentItem
        let cached = cachedDurationStorage
        lock.unlock()
        if let item {
            let d = CMTimeGetSeconds(item.duration)
            if d.isFinite && d > 0 { return d }
        }
        return cached
    }

    public var currentTime: TimeInterval {
        lock.lock()
        let currentPlayer = player
        let latest = latestFrameStorage?.presentationTime
        lock.unlock()
        if let currentPlayer {
            let t = CMTimeGetSeconds(currentPlayer.currentTime())
            if t.isFinite && t >= 0 { return t }
        }
        return latest ?? 0
    }

    public var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stateStorage == .playing
    }

    public var playbackRate: Float {
        get {
            lock.lock()
            defer { lock.unlock() }
            return configurationStorage.playbackRate
        }
        set {
            lock.lock()
            configurationStorage.playbackRate = newValue
            if let player, stateStorage == .playing {
                player.rate = effectivePlaybackRate(configurationStorage)
            }
            lock.unlock()
        }
    }

    public var volume: Float {
        get {
            lock.lock()
            defer { lock.unlock() }
            return configurationStorage.volume
        }
        set {
            let clamped = newValue.clamped(to: 0...1)
            lock.lock()
            configurationStorage.volume = clamped
            player?.volume = clamped
            lock.unlock()
        }
    }

    var debugPlaybackDescription: String {
        lock.lock()
        let player = player
        let currentItem = player?.currentItem
        let outputPair = currentItem.flatMap { outputsByItem[ObjectIdentifier($0)] }
        let outputCount = outputsByItem.count
        let loopingCount = playerLooper?.loopingPlayerItems.count ?? 0
        lock.unlock()
        guard let player else { return "no player" }
        let hostTime = CACurrentMediaTime()
        let outputTime = outputPair?.output.itemTime(forHostTime: hostTime) ?? .invalid
        let playerTime = player.currentTime()
        let hasNew = outputPair?.output.hasNewPixelBuffer(forItemTime: outputTime) ?? false
        return "rate=\(player.rate) time=\(CMTimeGetSeconds(playerTime)) outputTime=\(CMTimeGetSeconds(outputTime)) valid=\(outputTime.isValid) hasNew=\(hasNew) itemStatus=\(currentItem?.status.rawValue ?? -1) itemError=\(currentItem?.error?.localizedDescription ?? "nil") playerStatus=\(player.status.rawValue) outputs=\(outputCount) loopingItems=\(loopingCount) currentHasOutput=\(outputPair != nil)"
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
            lock.unlock()
        }
    }

    public func updateConfiguration(_ configuration: VideoPlaybackConfig) {
        lock.lock()
        let fpsChanged = configurationStorage.maxFPS != configuration.maxFPS
        configurationStorage = configuration
        if let player {
            player.volume = configuration.volume.clamped(to: 0...1)
            player.isMuted = configuration.isMuted
            if stateStorage == .playing {
                player.rate = effectivePlaybackRate(configuration)
                if fpsChanged {
                    startFrameTimerLocked()
                }
            }
        }
        lock.unlock()
    }

    public func load(url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw KabeError.fileNotFound(url.path)
        }
        teardownPlayback(finalState: .idle)
        try prepare(asset: AVURLAsset(url: url))
    }

    public func load(data: Data, fileExtension: String = "mp4") throws {
        guard !data.isEmpty else {
            throw KabeError.invalidFormat("Video data is empty")
        }
        teardownPlayback(finalState: .idle)
        let ext = fileExtension.isEmpty ? "mp4" : fileExtension.lowercased()
        // For large embedded video textures (e.g. 100 MB+ 4K HEVC inside .tex), spill to a temporary
        // file so AVFoundation can memory-map it for hardware VideoToolbox decoding without pinning
        // a full duplicate copy of the MP4 payload in Swift heap memory.
        if data.count > 4 * 1024 * 1024 {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("kabe-video-\(UUID().uuidString).\(ext)")
            try data.write(to: tempURL, options: .atomic)
            lock.lock()
            temporaryAssetURL = tempURL
            lock.unlock()
            try prepare(asset: AVURLAsset(url: tempURL))
            return
        }
        let delegate = InMemoryAssetResourceLoaderDelegate(data: data, fileExtension: ext)
        let loaderQueue = DispatchQueue(label: "dev.kabe.video.memory-loader.\(UUID().uuidString)")
        let schemeURL = URL(string: "kabe-memory://asset/video.\(ext)")!
        let asset = AVURLAsset(url: schemeURL)
        asset.resourceLoader.setDelegate(delegate, queue: loaderQueue)
        resourceLoaderDelegate = delegate
        resourceLoaderQueue = loaderQueue
        try prepare(asset: asset)
    }

    public func play() throws {
        lock.lock()
        guard let player else {
            stateStorage = .failed("No video is loaded")
            lock.unlock()
            throw KabeError.invalidFormat("No video is loaded")
        }
        ensureOutputsForKnownItemsLocked()
        applyPlaybackPropertiesLocked()
        player.playImmediately(atRate: effectivePlaybackRate(configurationStorage))
        startFrameTimerLocked()
        stateStorage = .playing
        lock.unlock()
    }

    public func pause() {
        lock.lock()
        frameTimer?.cancel()
        frameTimer = nil
        player?.pause()
        if stateStorage == .playing {
            stateStorage = .paused
        }
        lock.unlock()
    }

    public func resume() throws {
        try play()
    }

    public func stop() {
        teardownPlayback(finalState: .stopped)
    }

    public func seek(to seconds: TimeInterval) {
        lock.lock()
        let seekTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player?.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
        lock.unlock()
    }

    private func prepare(asset: AVURLAsset) throws {
        let templateItem = AVPlayerItem(asset: asset)
        templateItem.preferredForwardBufferDuration = 0.5
        let templateOutput = AVVideoWallpaperPlayer.makeVideoOutput()
        AVVideoWallpaperPlayer.add(templateOutput, to: templateItem)

        let queuePlayer = AVQueuePlayer(playerItem: templateItem)
        queuePlayer.automaticallyWaitsToMinimizeStalling = true
        queuePlayer.actionAtItemEnd = .none

        lock.lock()
        player = queuePlayer
        outputsByItem = [ObjectIdentifier(templateItem): (templateItem, templateOutput)]
        latestFrameStorage = nil
        cachedDurationStorage = 0
        stateStorage = .ready
        applyPlaybackPropertiesLocked()

        Task { [weak self, asset] in
            if let loadedDuration = try? await asset.load(.duration) {
                let seconds = CMTimeGetSeconds(loadedDuration)
                if seconds.isFinite && seconds > 0 {
                    self?.setCachedDuration(seconds)
                }
            }
        }

        if configurationStorage.loop {
            let looper = AVPlayerLooper(player: queuePlayer, templateItem: templateItem)
            playerLooper = looper
            ensureOutputsForKnownItemsLocked()
            loopingItemsObservation = looper.observe(\.loopingPlayerItems, options: [.new]) { [weak self] _, _ in
                self?.handleLoopingItemsDidChange()
            }
        } else {
            playerLooper = nil
            itemEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: templateItem,
                queue: nil
            ) { [weak self] _ in
                self?.pause()
            }
        }

        currentItemObservation = queuePlayer.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            self?.handleCurrentItemDidChange()
        }
        lock.unlock()
    }

    private func setCachedDuration(_ seconds: TimeInterval) {
        lock.lock()
        cachedDurationStorage = seconds
        lock.unlock()
    }

    private func handleCurrentItemDidChange() {
        lock.lock()
        ensureOutputsForKnownItemsLocked()
        lock.unlock()
    }

    private func handleLoopingItemsDidChange() {
        lock.lock()
        ensureOutputsForKnownItemsLocked()
        lock.unlock()
    }

    private func ensureOutputsForKnownItemsLocked() {
        guard let player else { return }
        var knownItems: [AVPlayerItem] = []
        var seen = Set<ObjectIdentifier>()

        func append(_ item: AVPlayerItem?) {
            guard let item else { return }
            let identifier = ObjectIdentifier(item)
            guard !seen.contains(identifier) else { return }
            seen.insert(identifier)
            knownItems.append(item)
        }

        append(player.currentItem)
        for item in player.items() {
            append(item)
        }
        if let playerLooper {
            for item in playerLooper.loopingPlayerItems {
                append(item)
            }
        }

        let validIdentifiers = seen
        for (identifier, pair) in outputsByItem where !validIdentifiers.contains(identifier) {
            AVVideoWallpaperPlayer.remove(pair.output, from: pair.item)
            outputsByItem.removeValue(forKey: identifier)
        }
        for item in knownItems {
            attachOutputIfNeededLocked(to: item)
        }
    }

    private func attachOutputIfNeededLocked(to item: AVPlayerItem) {
        let identifier = ObjectIdentifier(item)
        guard outputsByItem[identifier] == nil else { return }
        let output = AVVideoWallpaperPlayer.makeVideoOutput()
        AVVideoWallpaperPlayer.add(output, to: item)
        outputsByItem[identifier] = (item, output)
    }

    private func applyPlaybackPropertiesLocked() {
        player?.volume = configurationStorage.volume.clamped(to: 0...1)
        player?.isMuted = configurationStorage.isMuted
    }

    private func effectivePlaybackRate(_ configuration: VideoPlaybackConfig) -> Float {
        configuration.playbackRate.clamped(to: 0.05...8)
    }

    private func startFrameTimerLocked() {
        frameTimer?.cancel()
        let targetFPS = max(1, configurationStorage.maxFPS)
        let intervalMs = min(100, max(8, Int((1000.0 / Double(targetFPS)).rounded())))
        let timer = DispatchSource.makeTimerSource(queue: frameQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMs), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.pullFrame()
        }
        frameTimer = timer
        timer.resume()
    }

    private func pullFrame() {
        lock.lock()
        ensureOutputsForKnownItemsLocked()
        let output = player?.currentItem.flatMap { outputsByItem[ObjectIdentifier($0)]?.output }
        lock.unlock()
        guard let output else { return }

        var itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        if !itemTime.isValid || !itemTime.isNumeric {
            lock.lock()
            itemTime = player?.currentTime() ?? .zero
            lock.unlock()
        }
        guard output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let planes = textureConverter?.makeTexturePlanes(from: pixelBuffer)
        let directTexture = planes?.bgra ?? textureConverter?.makeTexture(from: pixelBuffer)
        let presentationTime = itemTime.isNumeric ? max(0, CMTimeGetSeconds(itemTime)) : 0
        let frame = VideoFrame(
            pixelBuffer: pixelBuffer,
            metalTexture: directTexture,
            presentationTime: presentationTime,
            size: CGSize(width: width, height: height),
            texturePlanes: planes
        )

        lock.lock()
        latestFrameStorage = frame
        let handler = frameHandler
        lock.unlock()
        handler?(frame)
    }

    private func teardownPlayback(finalState: VideoPlayerState) {
        lock.lock()
        frameTimer?.cancel()
        frameTimer = nil
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        loopingItemsObservation?.invalidate()
        loopingItemsObservation = nil
        if let itemEndObserver {
            NotificationCenter.default.removeObserver(itemEndObserver)
            self.itemEndObserver = nil
        }
        player?.pause()
        playerLooper?.disableLooping()
        for pair in outputsByItem.values {
            AVVideoWallpaperPlayer.remove(pair.output, from: pair.item)
        }
        outputsByItem.removeAll()
        playerLooper = nil
        player = nil
        latestFrameStorage = nil
        cachedDurationStorage = 0
        resourceLoaderDelegate = nil
        resourceLoaderQueue = nil
        let tempURL = temporaryAssetURL
        temporaryAssetURL = nil
        stateStorage = finalState
        lock.unlock()
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    // AVPlayerItem.add(_:)/remove(_:) are @MainActor in the macOS 15 SDK but
    // nonisolated in newer SDKs; the underlying ObjC entry points are safe to
    // call off the main actor and every call site is already serialized by `lock`.
    private static func add(_ output: AVPlayerItemVideoOutput, to item: AVPlayerItem) {
        let selector = NSSelectorFromString("addOutput:")
        precondition(item.responds(to: selector), "AVPlayerItem no longer responds to addOutput:")
        _ = item.perform(selector, with: output)
    }

    private static func remove(_ output: AVPlayerItemVideoOutput, from item: AVPlayerItem) {
        let selector = NSSelectorFromString("removeOutput:")
        precondition(item.responds(to: selector), "AVPlayerItem no longer responds to removeOutput:")
        _ = item.perform(selector, with: output)
    }

    private static func makeVideoOutput() -> AVPlayerItemVideoOutput {
        let attributes: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
        ]
        return AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
    }
}

private final class InMemoryAssetResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let data: Data
    private let fileExtension: String

    init(data: Data, fileExtension: String) {
        self.data = data
        self.fileExtension = fileExtension.lowercased()
        super.init()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let contentInformation = loadingRequest.contentInformationRequest {
            let fallbackType = contentTypeForExtension(fileExtension)
            if let allowedTypes = contentInformation.allowedContentTypes, !allowedTypes.isEmpty {
                contentInformation.contentType = allowedTypes.contains(fallbackType) ? fallbackType : allowedTypes[0]
            } else {
                contentInformation.contentType = fallbackType
            }
            contentInformation.contentLength = Int64(data.count)
            contentInformation.isByteRangeAccessSupported = true
            contentInformation.isEntireLengthAvailableOnDemand = true
        }

        if let dataRequest = loadingRequest.dataRequest {
            let totalLength = data.count
            while !loadingRequest.isCancelled {
                let currentOffset = Int(dataRequest.currentOffset)
                guard currentOffset >= 0, currentOffset < totalLength else { break }
                let endOffset: Int
                if dataRequest.requestsAllDataToEndOfResource {
                    endOffset = totalLength
                } else {
                    endOffset = min(totalLength, Int(dataRequest.requestedOffset) + dataRequest.requestedLength)
                }
                let remaining = endOffset - currentOffset
                guard remaining > 0 else { break }
                let chunkLength = min(remaining, 256 * 1024)
                dataRequest.respond(with: data.subdata(in: currentOffset..<(currentOffset + chunkLength)))
            }
        }

        loadingRequest.finishLoading()
        return true
    }

    private func contentTypeForExtension(_ fileExtension: String) -> String {
        switch fileExtension {
        case "mov":
            return AVFileType.mov.rawValue
        case "m4v":
            return AVFileType.m4v.rawValue
        default:
            return AVFileType.mp4.rawValue
        }
    }
}

private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
