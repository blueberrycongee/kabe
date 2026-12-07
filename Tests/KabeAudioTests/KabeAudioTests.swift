import XCTest
@testable import KabeAudio
import KabeCore

final class AudioSpectrumAnalyzerTests: XCTestCase {
    private let sampleRate = 48_000.0
    private let fftSize = 4_096

    func test440HzSineWavePeaksAtExpectedLogarithmicBin() {
        let analyzer = makeImmediateAnalyzer()
        let samples = sineWave(frequency: 440, count: fftSize)
        let silence = [Float](repeating: 0, count: fftSize)

        let snapshot = analyzer.processStereoPCM(left: samples, right: silence, timestamp: 1)
        let expectedBin = expectedLogarithmicBin(frequency: 440, outputCount: 64)

        XCTAssertEqual(snapshot.left16.count, 16)
        XCTAssertEqual(snapshot.left32.count, 32)
        XCTAssertEqual(snapshot.left64.count, 64)
        assertPeak(snapshot.left64, isNear: expectedBin, tolerance: 1)
        XCTAssertGreaterThan(snapshot.left64[expectedBin], 0.08)
        XCTAssertTrue(snapshot.right64.allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(snapshot.rmsLeft, 0.6)
        XCTAssertEqual(snapshot.rmsRight, 0)
        XCTAssertEqual(snapshot.timestamp, 1)
    }

    func test2kHzSineWavePeaksAtExpectedLogarithmicBin() {
        let analyzer = makeImmediateAnalyzer()
        let samples = sineWave(frequency: 2_000, count: fftSize)
        let silence = [Float](repeating: 0, count: fftSize)

        let snapshot = analyzer.processStereoPCM(left: samples, right: silence)
        let expectedBin = expectedLogarithmicBin(frequency: 2_000, outputCount: 64)

        assertPeak(snapshot.left64, isNear: expectedBin, tolerance: 1)
        XCTAssertGreaterThan(snapshot.left64[expectedBin], 0.08)
    }

    func testLeftAndRightChannelsAreIndependent() {
        let analyzer = makeImmediateAnalyzer()
        let left = sineWave(frequency: 440, count: fftSize)
        let right = sineWave(frequency: 2_000, count: fftSize)

        let snapshot = analyzer.processStereoPCM(left: left, right: right)
        let leftBin = expectedLogarithmicBin(frequency: 440, outputCount: 64)
        let rightBin = expectedLogarithmicBin(frequency: 2_000, outputCount: 64)

        assertPeak(snapshot.left64, isNear: leftBin, tolerance: 1)
        assertPeak(snapshot.right64, isNear: rightBin, tolerance: 1)
        XCTAssertLessThan(snapshot.left64[rightBin], snapshot.left64[leftBin])
        XCTAssertLessThan(snapshot.right64[leftBin], snapshot.right64[rightBin])
        XCTAssertGreaterThan(snapshot.rmsLeft, 0.6)
        XCTAssertGreaterThan(snapshot.rmsRight, 0.6)
    }

    func testSmallStreamingChunksFillBothChannelsTogether() {
        let analyzer = makeImmediateAnalyzer()
        let left = sineWave(frequency: 440, count: fftSize)
        let right = sineWave(frequency: 2_000, count: fftSize)
        let chunkSize = 512
        for start in stride(from: 0, to: fftSize, by: chunkSize) {
            let end = min(start + chunkSize, fftSize)
            _ = analyzer.processStereoPCM(
                left: Array(left[start..<end]),
                right: Array(right[start..<end])
            )
        }

        let snapshot = analyzer.snapshot()
        assertPeak(snapshot.left64, isNear: expectedLogarithmicBin(frequency: 440, outputCount: 64), tolerance: 1)
        assertPeak(snapshot.right64, isNear: expectedLogarithmicBin(frequency: 2_000, outputCount: 64), tolerance: 1)
        XCTAssertGreaterThan(snapshot.rmsLeft, 0.6)
        XCTAssertGreaterThan(snapshot.rmsRight, 0.6)
    }

    func testInterleavedPCMIsSplitIntoIndependentChannels() {
        let analyzer = makeImmediateAnalyzer()
        let left = sineWave(frequency: 440, count: fftSize)
        let right = [Float](repeating: 0, count: fftSize)
        var interleaved = [Float]()
        interleaved.reserveCapacity(fftSize * 2)
        for index in 0..<fftSize {
            interleaved.append(left[index])
            interleaved.append(right[index])
        }

        let snapshot = analyzer.processInterleavedPCM(interleaved)
        assertPeak(snapshot.left64, isNear: expectedLogarithmicBin(frequency: 440, outputCount: 64), tolerance: 1)
        XCTAssertTrue(snapshot.right64.allSatisfy { $0 == 0 })
    }

    func testAttackAndReleaseSmoothingConverge() {
        let analyzer = AudioSpectrumAnalyzer(
            configuration: AudioSpectrumConfiguration(
                sampleRate: sampleRate,
                fftSize: fftSize,
                attackSmoothing: 0.5,
                releaseSmoothing: 0.8,
                gain: 1,
                noiseFloor: 0
            )
        )
        let samples = sineWave(frequency: 440, count: fftSize)
        let silence = [Float](repeating: 0, count: fftSize)
        let bin = expectedLogarithmicBin(frequency: 440, outputCount: 64)

        let first = analyzer.processStereoPCM(left: samples, right: silence).left64[bin]
        let second = analyzer.processStereoPCM(left: samples, right: silence).left64[bin]
        let third = analyzer.processStereoPCM(left: samples, right: silence).left64[bin]
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThan(second, first)
        XCTAssertGreaterThan(third, second)
        XCTAssertLessThan(first, 0.7)

        let releaseFirst = analyzer.processStereoPCM(left: silence, right: silence).left64[bin]
        let releaseSecond = analyzer.processStereoPCM(left: silence, right: silence).left64[bin]
        XCTAssertGreaterThan(releaseFirst, 0)
        XCTAssertLessThan(releaseSecond, releaseFirst)
    }

    func testSilenceReturnsExactlyToZeroWhenUnsmoothed() {
        let analyzer = makeImmediateAnalyzer()
        let samples = sineWave(frequency: 440, count: fftSize)
        let silence = [Float](repeating: 0, count: fftSize)
        _ = analyzer.processStereoPCM(left: samples, right: samples)

        let snapshot = analyzer.processStereoPCM(left: silence, right: silence)
        XCTAssertTrue(snapshot.left16.allSatisfy { $0 == 0 })
        XCTAssertTrue(snapshot.right16.allSatisfy { $0 == 0 })
        XCTAssertTrue(snapshot.left32.allSatisfy { $0 == 0 })
        XCTAssertTrue(snapshot.right32.allSatisfy { $0 == 0 })
        XCTAssertTrue(snapshot.left64.allSatisfy { $0 == 0 })
        XCTAssertTrue(snapshot.right64.allSatisfy { $0 == 0 })
        XCTAssertEqual(snapshot.rmsLeft, 0)
        XCTAssertEqual(snapshot.rmsRight, 0)
        XCTAssertEqual(snapshot.peak, 0)
    }

    func testRingBufferWrapPreservesSpectralOrderingAcrossLongStreams() {
        let analyzer = makeImmediateAnalyzer()
        let sampleCount = fftSize * 2 + 517
        let left = sineWave(frequency: 440, count: sampleCount)
        let right = sineWave(frequency: 2_000, count: sampleCount)
        let chunkSize = 517
        for start in stride(from: 0, to: sampleCount, by: chunkSize) {
            let end = min(start + chunkSize, sampleCount)
            _ = analyzer.processStereoPCM(left: Array(left[start..<end]), right: Array(right[start..<end]))
        }

        let snapshot = analyzer.snapshot()
        assertPeak(snapshot.left64, isNear: expectedLogarithmicBin(frequency: 440, outputCount: 64), tolerance: 1)
        assertPeak(snapshot.right64, isNear: expectedLogarithmicBin(frequency: 2_000, outputCount: 64), tolerance: 1)
    }

    func testSnapshotAccessIsThreadSafe() {
        let analyzer = makeImmediateAnalyzer()
        let samples = sineWave(frequency: 440, count: 512)
        let silence = [Float](repeating: 0, count: 512)
        let queue = DispatchQueue(label: "AudioSpectrumAnalyzerTests.concurrent", attributes: .concurrent)
        let group = DispatchGroup()

        for _ in 0..<12 {
            group.enter()
            queue.async {
                for _ in 0..<80 {
                    _ = analyzer.processStereoPCM(left: samples, right: silence)
                    _ = analyzer.snapshot()
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
    }

    private func makeImmediateAnalyzer() -> AudioSpectrumAnalyzer {
        AudioSpectrumAnalyzer(
            configuration: AudioSpectrumConfiguration(
                sampleRate: sampleRate,
                fftSize: fftSize,
                attackSmoothing: 0,
                releaseSmoothing: 0,
                gain: 1,
                noiseFloor: 0
            )
        )
    }

    private func sineWave(frequency: Double, count: Int) -> [Float] {
        (0..<count).map {
            Float(sin(2 * Double.pi * frequency * Double($0) / sampleRate))
        }
    }

    private func expectedLogarithmicBin(frequency: Double, outputCount: Int) -> Int {
        let minimumFrequency = 20.0
        let nyquist = sampleRate / 2
        let scaled = log(frequency / minimumFrequency) / log(nyquist / minimumFrequency) * Double(outputCount)
        return min(outputCount - 1, max(0, Int(floor(scaled))))
    }

    private func assertPeak(_ values: [Float], isNear expectedBin: Int, tolerance: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard let maximum = values.max(), maximum > 0 else {
            XCTFail("Expected a non-zero spectrum", file: file, line: line)
            return
        }
        let actualBin = values.firstIndex(of: maximum) ?? -1
        XCTAssertLessThanOrEqual(abs(actualBin - expectedBin), tolerance, "peak bin \(actualBin), expected \(expectedBin)", file: file, line: line)
    }
}

final class AudioMonitoringServiceTests: XCTestCase {
    func testInjectedPCMUpdatesLatestSnapshot() {
        let service = AudioMonitoringService(
            analyzer: AudioSpectrumAnalyzer(
                configuration: AudioSpectrumConfiguration(attackSmoothing: 0, releaseSmoothing: 0, noiseFloor: 0)
            )
        )
        let count = 2_048
        let samples = (0..<count).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
        let silence = [Float](repeating: 0, count: count)

        let snapshot = service.injectStereoPCM(left: samples, right: silence)
        XCTAssertEqual(service.latestSnapshot, snapshot)
        XCTAssertGreaterThan(snapshot.peak, 0.9)
    }

    func testOtherAudioMutePolicyUsesCaptureSignal() {
        let service = AudioMonitoringService()
        var policy = PowerPolicy.balanced
        XCTAssertFalse(service.isOtherAudioPlaying)
        XCTAssertFalse(service.shouldMuteWallpaperAudio(policy: policy))
        policy.muteWhenOtherAudioPlays = false
        XCTAssertFalse(service.shouldMuteWallpaperAudio(policy: policy))
        XCTAssertEqual(service.captureState, .inactive)
    }
}

final class SystemAudioCaptureTests: XCTestCase {
    func testPeakMagnitudeUsesMaximumAbsoluteSample() {
        XCTAssertEqual(SystemAudioCapture.peakMagnitude([0.1, -0.25, 0.125]), 0.25)
        XCTAssertEqual(SystemAudioCapture.peakMagnitude([]), 0)
    }

    func testSilenceGateDeliversGracePeriodThenSkipsSilenceUntilAudioReturns() {
        let capture = SystemAudioCapture()
        let recorder = PCMRecorder()
        capture.setPCMHandler { audio in recorder.append(audio) }

        let start = CACurrentMediaTime()
        let loud = CapturedStereoAudio(left: [0.25], right: [0], sampleRate: 48_000, timestamp: start)
        let silent = CapturedStereoAudio(left: [0], right: [0], sampleRate: 48_000, timestamp: start)

        XCTAssertTrue(capture.processDecodedStereoAudio(loud, mediaTime: start))
        XCTAssertTrue(capture.processDecodedStereoAudio(silent, mediaTime: start + 0.2))
        XCTAssertTrue(capture.processDecodedStereoAudio(silent, mediaTime: start + 0.59))
        XCTAssertFalse(capture.processDecodedStereoAudio(silent, mediaTime: start + 0.61))
        XCTAssertFalse(capture.processDecodedStereoAudio(silent, mediaTime: start + 1.0))
        XCTAssertEqual(recorder.count, 3)
        XCTAssertEqual(capture.consecutiveSilentFrameCount, 4)

        XCTAssertTrue(capture.processDecodedStereoAudio(loud, mediaTime: start + 1.1))
        XCTAssertEqual(recorder.count, 4)
        XCTAssertEqual(capture.consecutiveSilentFrameCount, 0)
        XCTAssertTrue(capture.processDecodedStereoAudio(silent, mediaTime: start + 1.2))
        XCTAssertEqual(recorder.count, 5)
    }
}

final class SceneSoundEngineTests: XCTestCase {
    func testTracksLoadFromMemoryAndExposeIndependentVolumes() throws {
        let engine = SceneSoundEngine()
        let wavData = makePCM16MonoWAVData()
        try engine.loadTrack(id: "rain", data: wavData, mode: .loop, volume: 0.4)
        try engine.loadTrack(id: "thunder", data: wavData, mode: .random(minimumInterval: 1, maximumInterval: 3), volume: 0.8)

        let infos = engine.trackInfos
        XCTAssertEqual(infos.map(\.id), ["rain", "thunder"])
        XCTAssertEqual(engine.volume(forTrack: "rain"), 0.4)
        XCTAssertEqual(engine.volume(forTrack: "thunder"), 0.8)
        engine.setVolume(0.65, forTrack: "rain")
        XCTAssertEqual(engine.volume(forTrack: "rain"), 0.65)
        XCTAssertEqual(engine.volume(forTrack: "thunder"), 0.8)
    }

    func testStateMachineAndPauseStopsUnderlyingEngine() throws {
        let engine = SceneSoundEngine()
        try engine.loadTrack(id: "loop", data: makePCM16MonoWAVData(), mode: .loop, volume: 0.2)
        XCTAssertEqual(engine.currentState, .stopped)
        XCTAssertFalse(engine.isEngineRunning)

        do {
            try engine.play()
        } catch {
            throw XCTSkip("Audio output device is unavailable in this environment: \(error.localizedDescription)")
        }
        XCTAssertEqual(engine.currentState, .playing)
        XCTAssertTrue(engine.isEngineRunning)

        engine.pause()
        XCTAssertEqual(engine.currentState, .paused)
        XCTAssertFalse(engine.isEngineRunning)

        do {
            try engine.resume()
        } catch {
            XCTFail("Resume failed after a successful start: \(error.localizedDescription)")
        }
        XCTAssertEqual(engine.currentState, .playing)
        XCTAssertTrue(engine.isEngineRunning)

        engine.stop()
        XCTAssertEqual(engine.currentState, .stopped)
        XCTAssertFalse(engine.isEngineRunning)
    }

    func testMasterVolumeMuteAndUnload() throws {
        let engine = SceneSoundEngine()
        try engine.loadTrack(id: "single", data: makePCM16MonoWAVData(), mode: .single)
        engine.masterVolume = 0.35
        XCTAssertEqual(engine.masterVolume, 0.35)
        engine.isMuted = true
        XCTAssertTrue(engine.isMuted)
        engine.unloadTrack(id: "single")
        XCTAssertTrue(engine.trackInfos.isEmpty)
    }

    func testStreamedLoopingTrackPauseStopUnloadDoesNotDeadlock() throws {
        // 600,000 frames (> 512,000 threshold) exercises the AVAudioFile streaming path.
        let engine = SceneSoundEngine()
        engine.isMuted = true
        try engine.loadTrack(id: "long", data: makePCM16MonoWAVData(frameCount: 600_000), mode: .loop)
        XCTAssertEqual(engine.trackInfos.first?.frameCount, 600_000)
        do {
            try engine.play()
            for _ in 0..<8 {
                engine.pause()
                try engine.play()
                engine.stop()
                try engine.play()
            }
            engine.unloadTrack(id: "long")
            XCTAssertTrue(engine.trackInfos.isEmpty)
        } catch {
            throw XCTSkip("Audio output unavailable in this environment: \(error.localizedDescription)")
        }
    }

    private func makePCM16MonoWAVData(frameCount: Int = 4_410) -> Data {
        let sampleRate = 44_100
        let bytesPerSample = 2
        let dataByteCount = frameCount * bytesPerSample
        var data = Data()
        data.reserveCapacity(44 + dataByteCount)
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
        data.appendLittleEndian(UInt32(36 + dataByteCount))
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45])
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(UInt32(sampleRate))
        data.appendLittleEndian(UInt32(sampleRate * bytesPerSample))
        data.appendLittleEndian(UInt16(bytesPerSample))
        data.appendLittleEndian(UInt16(16))
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        data.appendLittleEndian(UInt32(dataByteCount))
        for frame in 0..<frameCount {
            let sample = Int16(sin(2 * Double.pi * 440 * Double(frame) / Double(sampleRate)) * 0.25 * Double(Int16.max))
            data.appendLittleEndian(sample)
        }
        return data
    }
}

private final class PCMRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var eventCount = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return eventCount
    }

    func append(_ audio: CapturedStereoAudio) {
        lock.lock()
        eventCount += 1
        lock.unlock()
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        append(UInt8(value & 0xff))
        append(UInt8((value >> 8) & 0xff))
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(value & 0xff))
        append(UInt8((value >> 8) & 0xff))
        append(UInt8((value >> 16) & 0xff))
        append(UInt8((value >> 24) & 0xff))
    }

    mutating func appendLittleEndian(_ value: Int16) {
        appendLittleEndian(UInt16(bitPattern: value))
    }
}
