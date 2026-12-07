import Accelerate
import Foundation
import KabeCore
import QuartzCore

public struct AudioSpectrumConfiguration: Sendable, Equatable {
    public var sampleRate: Double
    public var fftSize: Int
    public var attackSmoothing: Float
    public var releaseSmoothing: Float
    public var gain: Float
    public var noiseFloor: Float
    public var minimumFrequency: Double

    public init(
        sampleRate: Double = 48_000,
        fftSize: Int = 2_048,
        attackSmoothing: Float = 0.25,
        releaseSmoothing: Float = 0.72,
        gain: Float = 1.0,
        noiseFloor: Float = 0.0001,
        minimumFrequency: Double = 20.0
    ) {
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.attackSmoothing = attackSmoothing
        self.releaseSmoothing = releaseSmoothing
        self.gain = gain
        self.noiseFloor = noiseFloor
        self.minimumFrequency = minimumFrequency
    }
}

public final class AudioSpectrumAnalyzer: @unchecked Sendable {
    private struct LogBandMap {
        var weights: [[Float]]
        var ranges: [(start: Int, end: Int)]
        var normalizers: [Float]
    }

    private let stateLock = NSLock()
    private let fftSetup: FFTSetup
    private let fftSize: Int
    private let log2FFTSize: vDSP_Length
    private let sampleRate: Double
    private let minimumFrequency: Double
    private let fftMagnitudeCount: Int

    private var attackSmoothing: Float
    private var releaseSmoothing: Float
    private var gain: Float
    private var noiseFloor: Float

    private var leftRing: [Float]
    private var rightRing: [Float]
    private var writeIndex = 0
    private var validSampleCount = 0

    private var leftLinear: [Float]
    private var rightLinear: [Float]
    private var leftWindowed: [Float]
    private var rightWindowed: [Float]
    private var leftMagnitudes: [Float]
    private var rightMagnitudes: [Float]
    private var hannWindow: [Float]

    private var leftReal: UnsafeMutablePointer<Float>
    private var leftImaginary: UnsafeMutablePointer<Float>
    private var rightReal: UnsafeMutablePointer<Float>
    private var rightImaginary: UnsafeMutablePointer<Float>

    private var map16: LogBandMap
    private var map32: LogBandMap
    private var map64: LogBandMap

    private var smoothedLeft16 = [Float](repeating: 0, count: 16)
    private var smoothedRight16 = [Float](repeating: 0, count: 16)
    private var smoothedLeft32 = [Float](repeating: 0, count: 32)
    private var smoothedRight32 = [Float](repeating: 0, count: 32)
    private var smoothedLeft64 = [Float](repeating: 0, count: 64)
    private var smoothedRight64 = [Float](repeating: 0, count: 64)
    private var targetLeft16 = [Float](repeating: 0, count: 16)
    private var targetRight16 = [Float](repeating: 0, count: 16)
    private var targetLeft32 = [Float](repeating: 0, count: 32)
    private var targetRight32 = [Float](repeating: 0, count: 32)
    private var targetLeft64 = [Float](repeating: 0, count: 64)
    private var targetRight64 = [Float](repeating: 0, count: 64)

    private var currentSnapshot = AudioSpectrumSnapshot.silent

    public init(configuration: AudioSpectrumConfiguration = AudioSpectrumConfiguration()) {
        let powerOfTwo = AudioSpectrumAnalyzer.nearestPowerOfTwo(atLeast: 256, configuration.fftSize)
        fftSize = powerOfTwo
        log2FFTSize = vDSP_Length(log2(Double(powerOfTwo)))
        sampleRate = max(8_000, configuration.sampleRate)
        minimumFrequency = min(max(1, configuration.minimumFrequency), sampleRate * 0.25)
        attackSmoothing = configuration.attackSmoothing.clamped(to: 0...1)
        releaseSmoothing = configuration.releaseSmoothing.clamped(to: 0...1)
        gain = max(0, configuration.gain)
        noiseFloor = configuration.noiseFloor.clamped(to: 0...0.999)
        fftMagnitudeCount = powerOfTwo / 2 + 1

        leftRing = [Float](repeating: 0, count: powerOfTwo)
        rightRing = [Float](repeating: 0, count: powerOfTwo)
        leftLinear = [Float](repeating: 0, count: powerOfTwo)
        rightLinear = [Float](repeating: 0, count: powerOfTwo)
        leftWindowed = [Float](repeating: 0, count: powerOfTwo)
        rightWindowed = [Float](repeating: 0, count: powerOfTwo)
        leftMagnitudes = [Float](repeating: 0, count: fftMagnitudeCount)
        rightMagnitudes = [Float](repeating: 0, count: fftMagnitudeCount)
        hannWindow = [Float](repeating: 0, count: powerOfTwo)
        vDSP_hann_window(&hannWindow, vDSP_Length(powerOfTwo), Int32(vDSP_HANN_NORM))

        leftReal = UnsafeMutablePointer<Float>.allocate(capacity: powerOfTwo / 2)
        leftImaginary = UnsafeMutablePointer<Float>.allocate(capacity: powerOfTwo / 2)
        rightReal = UnsafeMutablePointer<Float>.allocate(capacity: powerOfTwo / 2)
        rightImaginary = UnsafeMutablePointer<Float>.allocate(capacity: powerOfTwo / 2)
        leftReal.initialize(repeating: 0, count: powerOfTwo / 2)
        leftImaginary.initialize(repeating: 0, count: powerOfTwo / 2)
        rightReal.initialize(repeating: 0, count: powerOfTwo / 2)
        rightImaginary.initialize(repeating: 0, count: powerOfTwo / 2)

        guard let setup = vDSP_create_fftsetup(log2FFTSize, FFTRadix(kFFTRadix2)) else {
            fatalError("Unable to create Accelerate FFT setup")
        }
        fftSetup = setup

        let nyquist = sampleRate / 2
        map16 = AudioSpectrumAnalyzer.makeLogBandMap(
            outputCount: 16,
            fftSize: powerOfTwo,
            sampleRate: sampleRate,
            minimumFrequency: minimumFrequency,
            maximumFrequency: nyquist
        )
        map32 = AudioSpectrumAnalyzer.makeLogBandMap(
            outputCount: 32,
            fftSize: powerOfTwo,
            sampleRate: sampleRate,
            minimumFrequency: minimumFrequency,
            maximumFrequency: nyquist
        )
        map64 = AudioSpectrumAnalyzer.makeLogBandMap(
            outputCount: 64,
            fftSize: powerOfTwo,
            sampleRate: sampleRate,
            minimumFrequency: minimumFrequency,
            maximumFrequency: nyquist
        )
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        leftReal.deallocate()
        leftImaginary.deallocate()
        rightReal.deallocate()
        rightImaginary.deallocate()
    }

    public var configuration: AudioSpectrumConfiguration {
        stateLock.lock()
        defer { stateLock.unlock() }
        return AudioSpectrumConfiguration(
            sampleRate: sampleRate,
            fftSize: fftSize,
            attackSmoothing: attackSmoothing,
            releaseSmoothing: releaseSmoothing,
            gain: gain,
            noiseFloor: noiseFloor,
            minimumFrequency: minimumFrequency
        )
    }

    public func setResponse(attackSmoothing: Float? = nil, releaseSmoothing: Float? = nil) {
        stateLock.lock()
        if let attackSmoothing {
            self.attackSmoothing = attackSmoothing.clamped(to: 0...1)
        }
        if let releaseSmoothing {
            self.releaseSmoothing = releaseSmoothing.clamped(to: 0...1)
        }
        stateLock.unlock()
    }

    public func setGain(_ gain: Float) {
        stateLock.lock()
        self.gain = max(0, gain)
        stateLock.unlock()
    }

    public func setNoiseFloor(_ noiseFloor: Float) {
        stateLock.lock()
        self.noiseFloor = noiseFloor.clamped(to: 0...0.999)
        stateLock.unlock()
    }

    public func snapshot() -> AudioSpectrumSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentSnapshot
    }

    public func reset() {
        stateLock.lock()
        leftRing.withUnsafeMutableBufferPointer { $0.baseAddress?.initialize(repeating: 0, count: fftSize) }
        rightRing.withUnsafeMutableBufferPointer { $0.baseAddress?.initialize(repeating: 0, count: fftSize) }
        writeIndex = 0
        validSampleCount = 0
        smoothedLeft16 = [Float](repeating: 0, count: 16)
        smoothedRight16 = [Float](repeating: 0, count: 16)
        smoothedLeft32 = [Float](repeating: 0, count: 32)
        smoothedRight32 = [Float](repeating: 0, count: 32)
        smoothedLeft64 = [Float](repeating: 0, count: 64)
        smoothedRight64 = [Float](repeating: 0, count: 64)
        currentSnapshot = .silent
        stateLock.unlock()
    }

    @discardableResult
    public func processStereoPCM(
        left: [Float],
        right: [Float],
        timestamp: TimeInterval = CACurrentMediaTime()
    ) -> AudioSpectrumSnapshot {
        left.withUnsafeBufferPointer { leftBuffer in
            right.withUnsafeBufferPointer { rightBuffer in
                processStereoPCM(left: leftBuffer, right: rightBuffer, timestamp: timestamp)
            }
        }
    }

    @discardableResult
    public func processInterleavedPCM(
        _ samples: [Float],
        timestamp: TimeInterval = CACurrentMediaTime()
    ) -> AudioSpectrumSnapshot {
        let frameCount = samples.count / 2
        var left = [Float]()
        var right = [Float]()
        left.reserveCapacity(frameCount)
        right.reserveCapacity(frameCount)
        for frame in 0..<frameCount {
            left.append(samples[frame * 2])
            right.append(samples[frame * 2 + 1])
        }
        return processStereoPCM(left: left, right: right, timestamp: timestamp)
    }

    @discardableResult
    public func processStereoPCM(
        left: UnsafeBufferPointer<Float>,
        right: UnsafeBufferPointer<Float>,
        timestamp: TimeInterval = CACurrentMediaTime()
    ) -> AudioSpectrumSnapshot {
        precondition(left.count == right.count, "Stereo PCM channel sample counts must match")
        guard !left.isEmpty else { return snapshot() }

        stateLock.lock()
        defer { stateLock.unlock() }

        appendStereo(left: left, right: right)

        linearize(ring: leftRing, into: &leftLinear)
        linearize(ring: rightRing, into: &rightLinear)

        let leftLevel = measure(leftLinear)
        let rightLevel = measure(rightLinear)

        multiplyByWindow(input: leftLinear, output: &leftWindowed)
        multiplyByWindow(input: rightLinear, output: &rightWindowed)
        computeFFTMagnitudes(input: &leftWindowed, real: leftReal, imaginary: leftImaginary, output: &leftMagnitudes)
        computeFFTMagnitudes(input: &rightWindowed, real: rightReal, imaginary: rightImaginary, output: &rightMagnitudes)

        mapMagnitudes(leftMagnitudes, using: map16, into: &targetLeft16)
        mapMagnitudes(rightMagnitudes, using: map16, into: &targetRight16)
        mapMagnitudes(leftMagnitudes, using: map32, into: &targetLeft32)
        mapMagnitudes(rightMagnitudes, using: map32, into: &targetRight32)
        mapMagnitudes(leftMagnitudes, using: map64, into: &targetLeft64)
        mapMagnitudes(rightMagnitudes, using: map64, into: &targetRight64)

        smooth(target: targetLeft16, into: &smoothedLeft16)
        smooth(target: targetRight16, into: &smoothedRight16)
        smooth(target: targetLeft32, into: &smoothedLeft32)
        smooth(target: targetRight32, into: &smoothedRight32)
        smooth(target: targetLeft64, into: &smoothedLeft64)
        smooth(target: targetRight64, into: &smoothedRight64)

        currentSnapshot = AudioSpectrumSnapshot(
            left16: smoothedLeft16,
            right16: smoothedRight16,
            left32: smoothedLeft32,
            right32: smoothedRight32,
            left64: smoothedLeft64,
            right64: smoothedRight64,
            rmsLeft: leftLevel.rms,
            rmsRight: rightLevel.rms,
            peak: max(leftLevel.peak, rightLevel.peak),
            timestamp: timestamp
        )
        return currentSnapshot
    }

    private func appendStereo(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        guard let leftBaseAddress = left.baseAddress, let rightBaseAddress = right.baseAddress else { return }
        let discarded = max(0, left.count - fftSize)
        if discarded > 0 {
            writeIndex = (writeIndex + discarded) % fftSize
        }
        var remaining = left.count - discarded
        var sourceOffset = discarded
        leftRing.withUnsafeMutableBufferPointer { leftRingBuffer in
            rightRing.withUnsafeMutableBufferPointer { rightRingBuffer in
                guard let leftRingBase = leftRingBuffer.baseAddress,
                      let rightRingBase = rightRingBuffer.baseAddress else { return }
                while remaining > 0 {
                    let chunk = min(remaining, fftSize - writeIndex)
                    memcpy(
                        leftRingBase.advanced(by: writeIndex), leftBaseAddress.advanced(by: sourceOffset),
                        chunk * MemoryLayout<Float>.stride)
                    memcpy(
                        rightRingBase.advanced(by: writeIndex), rightBaseAddress.advanced(by: sourceOffset),
                        chunk * MemoryLayout<Float>.stride)
                    writeIndex = (writeIndex + chunk) % fftSize
                    sourceOffset += chunk
                    remaining -= chunk
                }
            }
        }
        validSampleCount = min(fftSize, validSampleCount + left.count)
    }

    private func linearize(ring: [Float], into output: inout [Float]) {
        let leadingZeros = fftSize - validSampleCount
        ring.withUnsafeBufferPointer { ringBuffer in
            output.withUnsafeMutableBufferPointer { outputBuffer in
                guard let ringBase = ringBuffer.baseAddress, let outputBase = outputBuffer.baseAddress else { return }
                if leadingZeros > 0 {
                    memset(outputBase, 0, leadingZeros * MemoryLayout<Float>.stride)
                }
                guard validSampleCount > 0 else { return }
                let oldestIndex = (writeIndex + fftSize - validSampleCount) % fftSize
                let contiguousCount = min(validSampleCount, fftSize - oldestIndex)
                memcpy(
                    outputBase.advanced(by: leadingZeros), ringBase.advanced(by: oldestIndex),
                    contiguousCount * MemoryLayout<Float>.stride)
                let wrappedCount = validSampleCount - contiguousCount
                if wrappedCount > 0 {
                    memcpy(
                        outputBase.advanced(by: leadingZeros + contiguousCount), ringBase,
                        wrappedCount * MemoryLayout<Float>.stride)
                }
            }
        }
    }

    private func measure(_ samples: [Float]) -> (rms: Float, peak: Float) {
        guard validSampleCount > 0 else { return (0, 0) }
        var rms: Float = 0
        var peak: Float = 0
        let start = fftSize - validSampleCount
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            let validBase = baseAddress.advanced(by: start)
            let count = vDSP_Length(validSampleCount)
            vDSP_rmsqv(validBase, 1, &rms, count)
            vDSP_maxmgv(validBase, 1, &peak, count)
        }
        return (rms, peak)
    }

    private func multiplyByWindow(input: [Float], output: inout [Float]) {
        input.withUnsafeBufferPointer { inputBuffer in
            hannWindow.withUnsafeBufferPointer { windowBuffer in
                output.withUnsafeMutableBufferPointer { outputBuffer in
                    guard let inputBase = inputBuffer.baseAddress,
                          let windowBase = windowBuffer.baseAddress,
                          let outputBase = outputBuffer.baseAddress else { return }
                    vDSP_vmul(inputBase, 1, windowBase, 1, outputBase, 1, vDSP_Length(fftSize))
                }
            }
        }
    }

    private func computeFFTMagnitudes(
        input: inout [Float],
        real: UnsafeMutablePointer<Float>,
        imaginary: UnsafeMutablePointer<Float>,
        output: inout [Float]
    ) {
        let halfCount = fftSize / 2
        vDSP_vclr(real, 1, vDSP_Length(halfCount))
        vDSP_vclr(imaginary, 1, vDSP_Length(halfCount))
        input.withUnsafeMutableBufferPointer { inputBuffer in
            guard let inputBase = inputBuffer.baseAddress else { return }
            inputBase.withMemoryRebound(to: DSPComplex.self, capacity: halfCount) { complexInput in
                var splitComplex = DSPSplitComplex(realp: real, imagp: imaginary)
                vDSP_ctoz(complexInput, 2, &splitComplex, 1, vDSP_Length(halfCount))
                vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2FFTSize, FFTDirection(kFFTDirection_Forward))
            }
        }

        output.withUnsafeMutableBufferPointer { outputBuffer in
            guard let outputBase = outputBuffer.baseAddress else { return }
            outputBase[0] = abs(real[0])
            outputBase[halfCount] = abs(imaginary[0])
            if halfCount > 1 {
                var interiorSpectrum = DSPSplitComplex(realp: real.advanced(by: 1), imagp: imaginary.advanced(by: 1))
                vDSP_zvabs(&interiorSpectrum, 1, outputBase.advanced(by: 1), 1, vDSP_Length(halfCount - 1))
            }
            var scale = 4 / Float(fftSize)
            vDSP_vsmul(outputBase, 1, &scale, outputBase, 1, vDSP_Length(fftMagnitudeCount))
        }
    }

    private func mapMagnitudes(_ magnitudes: [Float], using map: LogBandMap, into output: inout [Float]) {
        magnitudes.withUnsafeBufferPointer { magnitudeBuffer in
            guard let magnitudeBase = magnitudeBuffer.baseAddress else { return }
            for band in 0..<map.weights.count {
                let range = map.ranges[band]
                let width = range.end - range.start
                guard width > 0 else {
                    output[band] = 0
                    continue
                }
                var weightedSum: Float = 0
                map.weights[band].withUnsafeBufferPointer { weightBuffer in
                    guard let weightBase = weightBuffer.baseAddress else { return }
                    vDSP_dotpr(weightBase, 1, magnitudeBase.advanced(by: range.start), 1, &weightedSum, vDSP_Length(width))
                }
                let normalized = weightedSum / max(map.normalizers[band], Float.leastNonzeroMagnitude)
                let gained = normalized * gain
                let denoised = gained <= noiseFloor ? 0 : (gained - noiseFloor) / max(1 - noiseFloor, Float.leastNonzeroMagnitude)
                output[band] = denoised.clamped(to: 0...1)
            }
        }
    }

    private func smooth(target: [Float], into current: inout [Float]) {
        for index in 0..<target.count {
            let coefficient = target[index] > current[index] ? attackSmoothing : releaseSmoothing
            var value = coefficient * current[index] + (1 - coefficient) * target[index]
            if target[index] == 0 && value < 0.0001 {
                value = 0
            }
            current[index] = value
        }
    }

    private static func nearestPowerOfTwo(atLeast minimum: Int, _ requested: Int) -> Int {
        var value = max(1, minimum)
        while value < requested && value < (1 << 16) {
            value <<= 1
        }
        return value
    }

    private static func makeLogBandMap(
        outputCount: Int,
        fftSize: Int,
        sampleRate: Double,
        minimumFrequency: Double,
        maximumFrequency: Double
    ) -> LogBandMap {
        let fftBinCount = fftSize / 2 + 1
        let fftBinWidth = sampleRate / Double(fftSize)
        var edges = [Double](repeating: 0, count: outputCount + 1)
        let ratio = maximumFrequency / minimumFrequency
        for index in 0...outputCount {
            edges[index] = minimumFrequency * pow(ratio, Double(index) / Double(outputCount))
        }

        var allWeights: [[Float]] = []
        var ranges: [(start: Int, end: Int)] = []
        var normalizers: [Float] = []
        allWeights.reserveCapacity(outputCount)
        ranges.reserveCapacity(outputCount)
        normalizers.reserveCapacity(outputCount)

        for band in 0..<outputCount {
            let bandStart = edges[band]
            let bandEnd = edges[band + 1]
            let firstCandidate = max(0, Int(floor((bandStart - fftBinWidth) / fftBinWidth)))
            let lastCandidate = min(fftBinCount - 1, Int(ceil((bandEnd + fftBinWidth) / fftBinWidth)))
            var weights: [Float] = []
            var start = firstCandidate
            var end = firstCandidate
            var normalizer: Float = 0

            if firstCandidate <= lastCandidate {
                var pending: [(index: Int, weight: Float)] = []
                for fftBin in firstCandidate...lastCandidate {
                    let center = Double(fftBin) * fftBinWidth
                    let low = max(0, center - fftBinWidth / 2)
                    let high = center + fftBinWidth / 2
                    let overlap = max(0, min(high, bandEnd) - max(low, bandStart))
                    if overlap > 0 {
                        let weight = Float(overlap / max(bandEnd - bandStart, Double.leastNonzeroMagnitude))
                        if weight > 0 {
                            pending.append((fftBin, weight))
                            normalizer += weight
                        }
                    }
                }
                if let first = pending.first, let last = pending.last {
                    start = first.index
                    end = last.index + 1
                    weights = [Float](repeating: 0, count: end - start)
                    for item in pending {
                        weights[item.index - start] = item.weight
                    }
                }
            }

            allWeights.append(weights)
            ranges.append((start, end))
            normalizers.append(max(normalizer, Float.leastNonzeroMagnitude))
        }

        return LogBandMap(weights: allWeights, ranges: ranges, normalizers: normalizers)
    }
}

private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
