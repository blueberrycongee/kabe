import Accelerate
import CoreAudioTypes
import CoreMedia
import Foundation
import KabeCore
import QuartzCore
import ScreenCaptureKit

public enum CaptureState: Equatable, Sendable {
    case inactive
    case starting
    case running
    case stopped
    case permissionDenied
    case unavailable(String)
    case failed(String)
}

public struct CapturedStereoAudio: Sendable {
    public var left: [Float]
    public var right: [Float]
    public var sampleRate: Double
    public var timestamp: TimeInterval

    public init(left: [Float], right: [Float], sampleRate: Double, timestamp: TimeInterval) {
        self.left = left
        self.right = right
        self.sampleRate = sampleRate
        self.timestamp = timestamp
    }
}

public final class SystemAudioCapture: NSObject, SCStreamOutput, @unchecked Sendable {
    public typealias PCMHandler = @Sendable (CapturedStereoAudio) -> Void
    public typealias StateHandler = @Sendable (CaptureState) -> Void

    private let stateLock = NSLock()
    private let sampleQueue = DispatchQueue(label: "dev.kabe.audio.capture", qos: .userInitiated)
    private var stream: SCStream?
    private var currentState: CaptureState = .inactive
    private var pcmHandler: PCMHandler?
    private var stateHandler: StateHandler?
    private var lastNonSilentAudioTimestamp: TimeInterval = 0
    private var hasNonSilentAudio = false
    private var consecutiveSilentFrames = 0
    static let silenceDeliveryGraceInterval: TimeInterval = 0.6

    var consecutiveSilentFrameCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return consecutiveSilentFrames
    }

    public override init() {
        super.init()
    }

    public var state: CaptureState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentState
    }

    public var isOtherAudioPlaying: Bool {
        stateLock.lock()
        let timestamp = lastNonSilentAudioTimestamp
        let running = currentState == .running
        stateLock.unlock()
        return running && CACurrentMediaTime() - timestamp < 0.35
    }

    public func setPCMHandler(_ handler: PCMHandler?) {
        stateLock.lock()
        pcmHandler = handler
        stateLock.unlock()
    }

    public func setStateHandler(_ handler: StateHandler?) {
        stateLock.lock()
        stateHandler = handler
        stateLock.unlock()
    }

    public func start() async {
        if state == .running || state == .starting {
            return
        }
        updateState(.starting)
        do {
            let content = try await SCShareableContent.current
            guard let display = content.displays.first else {
                updateState(.unavailable("No capturable display is available"))
                return
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 2

            let newStream = SCStream(filter: filter, configuration: configuration, delegate: nil)
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)

            storeStream(newStream)

            try await newStream.startCapture()
            updateState(.running)
        } catch {
            storeStream(nil)
            let nsError = error as NSError
            if nsError.code == -3801 {
                updateState(.permissionDenied)
            } else if nsError.code == -3814 || nsError.code == -3815 {
                updateState(.unavailable(nsError.localizedDescription))
            } else {
                updateState(.failed(nsError.localizedDescription))
            }
        }
    }

    public func stop() async {
        let existingStream = takeStream()

        if let existingStream {
            do {
                try await existingStream.stopCapture()
            } catch {
                // Stopping an already-stopped capture is intentionally non-fatal.
            }
        }
        updateState(.stopped)
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let audio = SystemAudioCapture.decodeStereoPCM(from: sampleBuffer) else {
            return
        }
        processDecodedStereoAudio(audio, mediaTime: CACurrentMediaTime())
    }

    @discardableResult
    func processDecodedStereoAudio(_ audio: CapturedStereoAudio, mediaTime: TimeInterval = CACurrentMediaTime()) -> Bool {
        let peak = max(
            SystemAudioCapture.peakMagnitude(audio.left),
            SystemAudioCapture.peakMagnitude(audio.right))

        stateLock.lock()
        let shouldDeliver: Bool
        if peak > 0.0001 {
            hasNonSilentAudio = true
            lastNonSilentAudioTimestamp = mediaTime
            consecutiveSilentFrames = 0
            shouldDeliver = true
        } else {
            consecutiveSilentFrames += 1
            let elapsedSinceAudio = max(0, mediaTime - lastNonSilentAudioTimestamp)
            shouldDeliver = hasNonSilentAudio && elapsedSinceAudio <= Self.silenceDeliveryGraceInterval
        }
        let handler = pcmHandler
        stateLock.unlock()

        guard shouldDeliver else { return false }
        handler?(audio)
        return true
    }

    static func peakMagnitude(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            vDSP_maxmgv(baseAddress, 1, &peak, vDSP_Length(buffer.count))
        }
        return peak
    }

    private func storeStream(_ newStream: SCStream?) {
        stateLock.lock()
        stream = newStream
        stateLock.unlock()
    }

    private func takeStream() -> SCStream? {
        stateLock.lock()
        let existingStream = stream
        stream = nil
        stateLock.unlock()
        return existingStream
    }

    private func updateState(_ newState: CaptureState) {
        stateLock.lock()
        currentState = newState
        let handler = stateHandler
        stateLock.unlock()
        handler?(newState)
    }

    private static func decodeStereoPCM(from sampleBuffer: CMSampleBuffer) -> CapturedStereoAudio? {
        guard CMSampleBufferIsValid(sampleBuffer),
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescriptionPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return nil
        }

        var bufferListSize = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard status == noErr, bufferListSize >= MemoryLayout<AudioBufferList>.size else { return nil }

        let bufferListMemory = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: 16)
        defer { bufferListMemory.deallocate() }
        var retainedBlockBuffer: CMBlockBuffer?
        status = bufferListMemory.withMemoryRebound(to: AudioBufferList.self, capacity: 1) { audioBufferList in
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: audioBufferList,
                bufferListSize: bufferListSize,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: 0,
                blockBufferOut: &retainedBlockBuffer
            )
        }
        guard status == noErr, retainedBlockBuffer != nil else { return nil }

        let streamDescription = streamDescriptionPointer.pointee
        let flags = streamDescription.mFormatFlags
        let isFloat = flags & kAudioFormatFlagIsFloat != 0
        let isSignedInteger = flags & kAudioFormatFlagIsSignedInteger != 0
        let isNonInterleaved = flags & kAudioFormatFlagIsNonInterleaved != 0
        let isBigEndian = flags & kAudioFormatFlagIsBigEndian != 0
        let channelCount = max(Int(streamDescription.mChannelsPerFrame), 1)
        let bitsPerChannel = Int(streamDescription.mBitsPerChannel)
        let bytesPerSample = max(bitsPerChannel / 8, 1)
        let bytesPerFrame = max(Int(streamDescription.mBytesPerFrame), bytesPerSample)
        let packetFrameCount = max(Int(CMSampleBufferGetNumSamples(sampleBuffer)), 0)

        guard packetFrameCount > 0, isFloat || isSignedInteger, bytesPerSample == 2 || bytesPerSample == 4 else {
            return nil
        }

        func scalar(in base: UnsafeRawPointer?, byteOffset: Int, byteLimit: Int) -> Float {
            guard let base, byteOffset >= 0, byteOffset + bytesPerSample <= byteLimit else { return 0 }
            if isFloat && bytesPerSample == 4 {
                let bits = base.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
                return Float(bitPattern: isBigEndian ? UInt32(bigEndian: bits) : bits)
            }
            if isSignedInteger && bytesPerSample == 2 {
                let value = base.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                let hostValue = isBigEndian ? Int16(bigEndian: value) : value
                return Float(hostValue) / Float(Int16.max)
            }
            if isSignedInteger && bytesPerSample == 4 {
                let value = base.loadUnaligned(fromByteOffset: byteOffset, as: Int32.self)
                let hostValue = isBigEndian ? Int32(bigEndian: value) : value
                return Float(hostValue) / Float(Int32.max)
            }
            return 0
        }

        let audioBufferList = bufferListMemory.assumingMemoryBound(to: AudioBufferList.self)
        let audioBuffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard !audioBuffers.isEmpty else { return nil }

        let frameCount: Int
        var copyNonInterleavedFloat = false
        if isNonInterleaved {
            let firstBuffer = audioBuffers[0]
            let secondBuffer = audioBuffers.count > 1 ? audioBuffers[1] : firstBuffer
            let firstFrames = Int(firstBuffer.mDataByteSize) / bytesPerFrame
            let secondFrames = Int(secondBuffer.mDataByteSize) / bytesPerFrame
            frameCount = min(packetFrameCount, firstFrames, channelCount > 1 ? secondFrames : firstFrames)
            copyNonInterleavedFloat = isFloat && bytesPerSample == 4 && !isBigEndian && bytesPerFrame == bytesPerSample
        } else {
            let buffer = audioBuffers[0]
            frameCount = min(packetFrameCount, Int(buffer.mDataByteSize) / bytesPerFrame)
        }

        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        if isNonInterleaved {
            let firstBuffer = audioBuffers[0]
            let secondBuffer = audioBuffers.count > 1 ? audioBuffers[1] : firstBuffer
            let firstBase = firstBuffer.mData.map { UnsafeRawPointer($0) }
            let secondBase = secondBuffer.mData.map { UnsafeRawPointer($0) }
            if copyNonInterleavedFloat {
                left.withUnsafeMutableBufferPointer { destination in
                    if let destinationBase = destination.baseAddress, let firstBase {
                        memcpy(destinationBase, firstBase, frameCount * MemoryLayout<Float>.stride)
                    }
                }
                right.withUnsafeMutableBufferPointer { destination in
                    if let destinationBase = destination.baseAddress, let secondBase {
                        memcpy(destinationBase, secondBase, frameCount * MemoryLayout<Float>.stride)
                    }
                }
            } else {
                for frame in 0..<frameCount {
                    let byteOffset = frame * bytesPerFrame
                    left[frame] = scalar(in: firstBase, byteOffset: byteOffset, byteLimit: Int(firstBuffer.mDataByteSize))
                    right[frame] = scalar(in: secondBase, byteOffset: byteOffset, byteLimit: Int(secondBuffer.mDataByteSize))
                }
            }
        } else {
            let buffer = audioBuffers[0]
            let base = buffer.mData.map { UnsafeRawPointer($0) }
            let byteLimit = Int(buffer.mDataByteSize)
            for frame in 0..<frameCount {
                let firstOffset = frame * bytesPerFrame
                let secondOffset = channelCount > 1 ? firstOffset + bytesPerSample : firstOffset
                left[frame] = scalar(in: base, byteOffset: firstOffset, byteLimit: byteLimit)
                right[frame] = scalar(in: base, byteOffset: secondOffset, byteLimit: byteLimit)
            }
        }

        guard !left.isEmpty else { return nil }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestamp = presentationTime.isValid && presentationTime.isNumeric ? CMTimeGetSeconds(presentationTime) : CACurrentMediaTime()
        return CapturedStereoAudio(
            left: left,
            right: right,
            sampleRate: streamDescription.mSampleRate,
            timestamp: timestamp
        )
    }
}

public final class AudioMonitoringService: @unchecked Sendable {
    private let stateLock = NSLock()
    private let capture: SystemAudioCapture

    public let analyzer: AudioSpectrumAnalyzer

    public init(
        analyzer: AudioSpectrumAnalyzer = AudioSpectrumAnalyzer(),
        capture: SystemAudioCapture = SystemAudioCapture()
    ) {
        self.analyzer = analyzer
        self.capture = capture
        capture.setPCMHandler { [weak analyzer] audio in
            analyzer?.processStereoPCM(left: audio.left, right: audio.right, timestamp: audio.timestamp)
        }
    }

    public var captureState: CaptureState {
        capture.state
    }

    public var latestSnapshot: AudioSpectrumSnapshot {
        analyzer.snapshot()
    }

    public var isOtherAudioPlaying: Bool {
        capture.isOtherAudioPlaying
    }

    public func shouldMuteWallpaperAudio(policy: PowerPolicy) -> Bool {
        policy.muteWhenOtherAudioPlays && isOtherAudioPlaying
    }

    public func startSystemCapture() async {
        await capture.start()
    }

    public func stopSystemCapture() async {
        await capture.stop()
    }

    @discardableResult
    public func injectStereoPCM(left: [Float], right: [Float], timestamp: TimeInterval = CACurrentMediaTime()) -> AudioSpectrumSnapshot {
        analyzer.processStereoPCM(left: left, right: right, timestamp: timestamp)
    }

    public func setStateHandler(_ handler: SystemAudioCapture.StateHandler?) {
        stateLock.lock()
        capture.setStateHandler(handler)
        stateLock.unlock()
    }
}
