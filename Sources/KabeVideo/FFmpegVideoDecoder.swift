import CoreVideo
import Darwin
import Foundation
import KabeCore
import QuartzCore

public struct FFmpegVideoStreamInfo: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var duration: TimeInterval?
    public var codecName: String

    public init(width: Int, height: Int, frameRate: Double, duration: TimeInterval?, codecName: String) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.duration = duration
        self.codecName = codecName
    }
}

public final class FFmpegVideoDecoder: VideoFrameSource, @unchecked Sendable {
    private final class DecodeSession: @unchecked Sendable {
        let process: Process
        let outputHandle: FileHandle
        let pixelBufferPool: CVPixelBufferPool
        let width: Int
        let height: Int
        let bytesPerFrame: Int
        let sourceFrameRate: Double
        let startTime: TimeInterval
        let readerFinished = DispatchSemaphore(value: 0)
        private let cancellationLock = NSLock()
        private var cancelled = false

        init(
            process: Process,
            outputHandle: FileHandle,
            pixelBufferPool: CVPixelBufferPool,
            width: Int,
            height: Int,
            sourceFrameRate: Double,
            startTime: TimeInterval
        ) {
            self.process = process
            self.outputHandle = outputHandle
            self.pixelBufferPool = pixelBufferPool
            self.width = width
            self.height = height
            self.bytesPerFrame = width * height * 4
            self.sourceFrameRate = sourceFrameRate
            self.startTime = startTime
        }

        var isCancelled: Bool {
            cancellationLock.lock()
            defer { cancellationLock.unlock() }
            return cancelled
        }

        func markReaderFinished() {
            readerFinished.signal()
        }

        func terminateAndWait() {
            cancellationLock.lock()
            cancelled = true
            cancellationLock.unlock()

            if process.isRunning {
                process.terminate()
            }

            if readerFinished.wait(timeout: .now() + 0.5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = readerFinished.wait(timeout: .now() + 0.75)
            }
            try? outputHandle.close()
        }
    }

    private struct FFprobeOutput: Decodable {
        struct Stream: Decodable {
            let width: Int?
            let height: Int?
            let codec_name: String?
            let avg_frame_rate: String?
            let r_frame_rate: String?
            let duration: String?
        }

        struct Format: Decodable {
            let duration: String?
        }

        let streams: [Stream]
        let format: Format?
    }

    private let lock = NSLock()
    private let textureConverter: MetalTextureConverter?
    private var configurationStorage: VideoPlaybackConfig
    private var stateStorage: VideoPlayerState = .idle
    private var frameHandler: (@Sendable (VideoFrame) -> Void)?
    private var latestFrameStorage: VideoFrame?
    private var inputURL: URL?
    private var temporaryInputURL: URL?
    private var streamInfoStorage: FFmpegVideoStreamInfo?
    private var decodeSession: DecodeSession?
    private var resumeTime: TimeInterval = 0
    private var ffmpegURL: URL?

    public init(
        configuration: VideoPlaybackConfig = VideoPlaybackConfig(),
        ffmpegPath: String? = nil,
        textureConverter: MetalTextureConverter? = nil
    ) {
        configurationStorage = configuration
        ffmpegURL = FFmpegVideoDecoder.locateFFmpeg(customPath: ffmpegPath)
        if let textureConverter {
            self.textureConverter = textureConverter
        } else {
            self.textureConverter = try? MetalTextureConverter()
        }
    }

    deinit {
        decodeSession?.terminateAndWait()
        if let temporaryInputURL {
            try? FileManager.default.removeItem(at: temporaryInputURL)
        }
    }

    public static func locateFFmpeg(customPath: String? = nil) -> URL? {
        let candidates = [
            customPath,
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
        ].compactMap { $0 }
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public static func locateFFprobe(ffmpegURL: URL? = nil) -> URL? {
        var candidates: [String] = []
        if let ffmpegURL {
            candidates.append(ffmpegURL.deletingLastPathComponent().appendingPathComponent("ffprobe").path)
        }
        candidates.append("/opt/homebrew/bin/ffprobe")
        candidates.append("/usr/local/bin/ffprobe")
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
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
        defer { lock.unlock() }
        return streamInfoStorage?.duration ?? 0
    }

    public var currentTime: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return latestFrameStorage?.presentationTime ?? resumeTime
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
            lock.lock()
            configurationStorage.volume = min(max(newValue, 0), 1)
            lock.unlock()
        }
    }

    public var streamInfo: FFmpegVideoStreamInfo? {
        lock.lock()
        defer { lock.unlock() }
        return streamInfoStorage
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

    public var isDecoderProcessRunning: Bool {
        lock.lock()
        let running = decodeSession?.process.isRunning ?? false
        lock.unlock()
        return running
    }

    public func updateConfiguration(_ configuration: VideoPlaybackConfig) {
        lock.lock()
        configurationStorage = configuration
        lock.unlock()
    }

    public func load(url: URL) throws {
        teardownPlayback(finalState: .idle, removeInput: true)
        guard let ffmpegURL else {
            throw KabeError.fileNotFound("ffmpeg executable (looked in /opt/homebrew/bin and /usr/local/bin)")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw KabeError.fileNotFound(url.path)
        }
        let info = try FFmpegVideoDecoder.probeVideo(at: url, ffmpegURL: ffmpegURL)
        guard info.width > 0, info.height > 0, info.frameRate.isFinite, info.frameRate > 0 else {
            throw KabeError.invalidFormat("Unsupported or invalid video stream in \(url.path)")
        }

        lock.lock()
        inputURL = url
        streamInfoStorage = info
        resumeTime = 0
        stateStorage = .ready
        lock.unlock()
    }

    public func load(data: Data, fileExtension: String = "webm") throws {
        guard !data.isEmpty else {
            throw KabeError.invalidFormat("Video data is empty")
        }
        teardownPlayback(finalState: .idle, removeInput: true)
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("KabeVideo-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension.isEmpty ? "webm" : fileExtension)
        do {
            try data.write(to: temporaryURL, options: .atomic)
            try load(url: temporaryURL)
            lock.lock()
            temporaryInputURL = temporaryURL
            lock.unlock()
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    public func play() throws {
        lock.lock()
        guard stateStorage != .playing else {
            lock.unlock()
            return
        }
        guard let inputURL, let streamInfo = streamInfoStorage, let ffmpegURL else {
            stateStorage = .failed("No video is loaded or ffmpeg is unavailable")
            lock.unlock()
            throw KabeError.invalidFormat("No video is loaded or ffmpeg is unavailable")
        }
        let startTime = normalizedStartTime(resumeTime, duration: streamInfo.duration)
        do {
            let session = try makeDecodeSession(
                inputURL: inputURL,
                info: streamInfo,
                ffmpegURL: ffmpegURL,
                startTime: startTime,
                loop: configurationStorage.loop
            )
            decodeSession = session
            stateStorage = .playing
            lock.unlock()
            Thread.detachNewThread { [weak self] in
                guard let self else {
                    session.markReaderFinished()
                    return
                }
                self.decodeLoop(session: session)
                session.markReaderFinished()
            }
        } catch {
            stateStorage = .failed(error.localizedDescription)
            lock.unlock()
            throw error
        }
    }

    public func pause() {
        lock.lock()
        if let latestFrameStorage {
            resumeTime = latestFrameStorage.presentationTime
        }
        let session = decodeSession
        decodeSession = nil
        if stateStorage == .playing {
            stateStorage = .paused
        }
        lock.unlock()
        session?.terminateAndWait()
    }

    public func resume() throws {
        try play()
    }

    public func stop() {
        teardownPlayback(finalState: .stopped, removeInput: false)
    }

    public func seek(to seconds: TimeInterval) {
        lock.lock()
        let wasPlaying = stateStorage == .playing
        let session = decodeSession
        decodeSession = nil
        resumeTime = max(0, seconds)
        latestFrameStorage = nil
        lock.unlock()
        session?.terminateAndWait()
        if wasPlaying {
            do {
                try play()
            } catch {
                lock.lock()
                stateStorage = .failed(error.localizedDescription)
                lock.unlock()
            }
        }
    }

    public static let defaultMaxOutputWidth = 1920

    public static func scaledOutputDimensions(
        width: Int,
        height: Int,
        maxWidth: Int = defaultMaxOutputWidth
    ) -> (width: Int, height: Int) {
        let clampedW = max(2, width)
        let clampedH = max(2, height)
        guard clampedW > maxWidth, maxWidth >= 2 else {
            return (clampedW, clampedH)
        }
        let scale = Double(maxWidth) / Double(clampedW)
        let outW = max(2, (maxWidth / 2) * 2)
        let rawH = Int((Double(clampedH) * scale).rounded())
        let outH = max(2, (rawH / 2) * 2)
        return (outW, outH)
    }

    public static func videoFilterString(
        sourceWidth: Int,
        sourceHeight: Int,
        sourceFrameRate: Double,
        maxWidth: Int = defaultMaxOutputWidth,
        maxFPS: Int
    ) -> String? {
        var filters: [String] = []
        let scaled = scaledOutputDimensions(width: sourceWidth, height: sourceHeight, maxWidth: maxWidth)
        if scaled.width != sourceWidth || scaled.height != sourceHeight {
            filters.append("scale=\(scaled.width):\(scaled.height)")
        }
        if maxFPS > 0 && sourceFrameRate > Double(maxFPS) + 0.5 {
            filters.append("fps=\(maxFPS)")
        }
        return filters.isEmpty ? nil : filters.joined(separator: ",")
    }

    private func makeDecodeSession(
        inputURL: URL,
        info: FFmpegVideoStreamInfo,
        ffmpegURL: URL,
        startTime: TimeInterval,
        loop: Bool
    ) throws -> DecodeSession {
        let scaled = Self.scaledOutputDimensions(width: info.width, height: info.height)
        let maxFPS = max(1, configurationStorage.maxFPS)
        let effectiveFPS = min(info.frameRate, Double(maxFPS))
        guard let pixelBufferPool = FFmpegVideoDecoder.makePixelBufferPool(width: scaled.width, height: scaled.height) else {
            throw KabeError.ioError("Unable to create video pixel buffer pool")
        }

        var arguments = [
            "-hide_banner",
            "-nostdin",
            "-loglevel", "error",
            "-hwaccel", "auto",
            "-threads", "0",
        ]
        if loop {
            arguments.append(contentsOf: ["-stream_loop", "-1"])
        }
        if startTime > 0 {
            arguments.append(contentsOf: ["-ss", String(format: "%.6f", startTime)])
        }
        arguments.append(contentsOf: [
            "-i", inputURL.path,
            "-map", "0:v:0",
            "-an",
            "-sn",
            "-dn",
        ])
        if let filter = Self.videoFilterString(
            sourceWidth: info.width,
            sourceHeight: info.height,
            sourceFrameRate: info.frameRate,
            maxFPS: maxFPS
        ) {
            arguments.append(contentsOf: ["-vf", filter])
        }
        arguments.append(contentsOf: [
            "-f", "rawvideo",
            "-pix_fmt", "bgra",
            "pipe:1",
        ])

        let process = Process()
        let outputPipe = Pipe()
        process.executableURL = ffmpegURL
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return DecodeSession(
            process: process,
            outputHandle: outputPipe.fileHandleForReading,
            pixelBufferPool: pixelBufferPool,
            width: scaled.width,
            height: scaled.height,
            sourceFrameRate: max(1, effectiveFPS),
            startTime: startTime
        )
    }

    private func decodeLoop(session: DecodeSession) {
        var frameBytes = [UInt8](repeating: 0, count: session.bytesPerFrame)
        frameBytes.withUnsafeMutableBytes { rawFrameBuffer in
            var frameIndex: Int64 = 0
            var nextPresentationHostTime = CACurrentMediaTime()
            while !session.isCancelled {
                let bytesRead = readFullFrame(from: session.outputHandle.fileDescriptor, into: rawFrameBuffer, session: session)
                guard bytesRead == session.bytesPerFrame, !session.isCancelled else { break }

                let rate = effectivePlaybackRate()
                let frameInterval = 1 / max(session.sourceFrameRate * Double(rate), 0.01)
                waitUntil(hostTime: nextPresentationHostTime, session: session)
                guard !session.isCancelled else { break }

                if let pixelBuffer = copyToPixelBuffer(
                    bytes: rawFrameBuffer,
                    width: session.width,
                    height: session.height,
                    pool: session.pixelBufferPool
                ) {
                    emitFrame(
                        pixelBuffer: pixelBuffer,
                        presentationTime: session.startTime + Double(frameIndex) / session.sourceFrameRate,
                        session: session
                    )
                }
                frameIndex += 1
                nextPresentationHostTime += frameInterval
                if CACurrentMediaTime() - nextPresentationHostTime > 0.25 {
                    nextPresentationHostTime = CACurrentMediaTime()
                }
            }
        }
        session.process.waitUntilExit()
        decodeLoopDidFinish(session: session)
    }

    private func readFullFrame(
        from fileDescriptor: Int32,
        into buffer: UnsafeMutableRawBufferPointer,
        session: DecodeSession
    ) -> Int {
        guard let baseAddress = buffer.baseAddress else { return 0 }
        var totalRead = 0
        while totalRead < buffer.count, !session.isCancelled {
            let result = Darwin.read(fileDescriptor, baseAddress.advanced(by: totalRead), buffer.count - totalRead)
            if result > 0 {
                totalRead += result
            } else if result == 0 {
                break
            } else if errno != EINTR {
                break
            }
        }
        return totalRead
    }

    private func waitUntil(hostTime: TimeInterval, session: DecodeSession) {
        while !session.isCancelled {
            let remaining = hostTime - CACurrentMediaTime()
            guard remaining > 0 else { return }
            Thread.sleep(forTimeInterval: min(remaining, 0.005))
        }
    }

    private func copyToPixelBuffer(
        bytes: UnsafeMutableRawBufferPointer,
        width: Int,
        height: Int,
        pool: CVPixelBufferPool
    ) -> CVPixelBuffer? {
        guard let sourceBaseAddress = bytes.baseAddress else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, CVPixelBufferLockFlags(rawValue: 0))
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, CVPixelBufferLockFlags(rawValue: 0)) }
        guard let destinationBaseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let destinationBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let sourceBytesPerRow = width * 4
        for row in 0..<height {
            memcpy(
                destinationBaseAddress.advanced(by: row * destinationBytesPerRow),
                sourceBaseAddress.advanced(by: row * sourceBytesPerRow),
                sourceBytesPerRow
            )
        }
        return pixelBuffer
    }

    private func emitFrame(pixelBuffer: CVPixelBuffer, presentationTime: TimeInterval, session: DecodeSession) {
        let planes = textureConverter?.makeTexturePlanes(from: pixelBuffer)
        let texture = planes?.bgra ?? textureConverter?.makeTexture(from: pixelBuffer)
        let frame = VideoFrame(
            pixelBuffer: pixelBuffer,
            metalTexture: texture,
            presentationTime: presentationTime,
            size: CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)),
            texturePlanes: planes
        )

        lock.lock()
        guard decodeSession === session, !session.isCancelled else {
            lock.unlock()
            return
        }
        latestFrameStorage = frame
        let handler = frameHandler
        lock.unlock()
        handler?(frame)
    }

    private func decodeLoopDidFinish(session: DecodeSession) {
        lock.lock()
        if decodeSession === session {
            decodeSession = nil
            if stateStorage == .playing {
                stateStorage = configurationStorage.loop ? .failed("ffmpeg loop ended unexpectedly") : .stopped
            }
        }
        lock.unlock()
    }

    private func effectivePlaybackRate() -> Float {
        lock.lock()
        let rate = configurationStorage.playbackRate.clamped(to: 0.05...8)
        lock.unlock()
        return rate
    }

    private func normalizedStartTime(_ time: TimeInterval, duration: TimeInterval?) -> TimeInterval {
        guard let duration, duration.isFinite, duration > 0 else { return max(0, time) }
        let positive = max(0, time)
        return positive.truncatingRemainder(dividingBy: duration)
    }

    private func teardownPlayback(finalState: VideoPlayerState, removeInput: Bool) {
        lock.lock()
        let session = decodeSession
        decodeSession = nil
        let temporaryURL = temporaryInputURL
        if removeInput {
            inputURL = nil
            streamInfoStorage = nil
            temporaryInputURL = nil
            resumeTime = 0
        }
        latestFrameStorage = nil
        stateStorage = finalState
        lock.unlock()

        session?.terminateAndWait()
        if removeInput, let temporaryURL {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }

    public static func probeStreamInfo(at url: URL, ffmpegPath: String? = nil) throws -> FFmpegVideoStreamInfo {
        guard let ffmpegURL = locateFFmpeg(customPath: ffmpegPath) else {
            throw KabeError.fileNotFound("ffmpeg executable (looked in /opt/homebrew/bin and /usr/local/bin)")
        }
        return try probeVideo(at: url, ffmpegURL: ffmpegURL)
    }

    private static func probeVideo(at url: URL, ffmpegURL: URL) throws -> FFmpegVideoStreamInfo {
        if let ffprobeURL = FFmpegVideoDecoder.locateFFprobe(ffmpegURL: ffmpegURL),
           let info = try? probeWithFFprobe(at: url, ffprobeURL: ffprobeURL) {
            return info
        }
        return try probeWithFFmpegBanner(at: url, ffmpegURL: ffmpegURL)
    }

    private static func probeWithFFprobe(at url: URL, ffprobeURL: URL) throws -> FFmpegVideoStreamInfo {
        let process = Process()
        let outputPipe = Pipe()
        process.executableURL = ffprobeURL
        process.arguments = [
            "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "stream=width,height,codec_name,avg_frame_rate,r_frame_rate,duration:format=duration",
            "-of", "json",
            url.path,
        ]
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw KabeError.invalidFormat("ffprobe could not inspect \(url.path)")
        }
        let probeOutput = try JSONDecoder().decode(FFprobeOutput.self, from: data)
        guard let stream = probeOutput.streams.first,
              let width = stream.width,
              let height = stream.height else {
            throw KabeError.invalidFormat("No video stream in \(url.path)")
        }
        let frameRate = FFmpegVideoDecoder.parseRational(stream.avg_frame_rate)
            ?? FFmpegVideoDecoder.parseRational(stream.r_frame_rate)
            ?? 0
        let duration = stream.duration.flatMap(Double.init) ?? probeOutput.format?.duration.flatMap(Double.init)
        return FFmpegVideoStreamInfo(
            width: width,
            height: height,
            frameRate: frameRate,
            duration: duration,
            codecName: stream.codec_name ?? "unknown"
        )
    }

    private static func probeWithFFmpegBanner(at url: URL, ffmpegURL: URL) throws -> FFmpegVideoStreamInfo {
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = ffmpegURL
        process.arguments = ["-hide_banner", "-i", url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else {
            throw KabeError.invalidFormat("ffmpeg could not inspect \(url.path)")
        }

        let duration = FFmpegVideoDecoder.parseDuration(from: text)
        guard let videoMatch = text.range(of: #"Video:\s*([^,]+).*?(\d{2,5})x(\d{2,5}).*?([0-9]+(?:\.[0-9]+)?)\s*fps"#, options: .regularExpression) else {
            throw KabeError.invalidFormat("No video stream in \(url.path)")
        }
        let fields = text[videoMatch].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let dimensions = text[videoMatch].firstMatch(of: #/(\d{2,5})x(\d{2,5})/#)
        let fps = text[videoMatch].firstMatch(of: #/([0-9]+(?:\.[0-9]+)?)\s*fps/#)
        guard let widthMatch = dimensions, let fpsMatch = fps,
              let width = Int(widthMatch.1), let height = Int(widthMatch.2), let frameRate = Double(fpsMatch.1) else {
            throw KabeError.invalidFormat("Unable to parse video stream in \(url.path)")
        }
        let codec = fields.first?.replacingOccurrences(of: #"^Video:\s*"#, with: "", options: .regularExpression) ?? "unknown"
        return FFmpegVideoStreamInfo(width: width, height: height, frameRate: frameRate, duration: duration, codecName: codec)
    }

    private static func parseRational(_ value: String?) -> Double? {
        guard let value, !value.isEmpty else { return nil }
        let parts = value.split(separator: "/")
        guard let numerator = Double(parts[0]) else { return nil }
        if parts.count == 2, let denominator = Double(parts[1]), denominator != 0 {
            return numerator / denominator
        }
        return numerator
    }

    private static func parseDuration(from text: String) -> TimeInterval? {
        guard let match = text.firstMatch(of: #/Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)/#) else { return nil }
        guard let hours = Double(match.1), let minutes = Double(match.2), let seconds = Double(match.3) else { return nil }
        return hours * 3_600 + minutes * 60 + seconds
    }

    private static func makePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        let pixelBufferAttributes: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
        ]
        let poolAttributes: [String: any Sendable] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 4,
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            nil,
            poolAttributes as CFDictionary,
            pixelBufferAttributes as CFDictionary,
            &pool
        )
        guard status == kCVReturnSuccess else { return nil }
        return pool
    }
}

private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
