import Darwin
import Foundation
import KabeCore
import QuartzCore

/// Sliding-window frame telemetry plus real Mach task CPU/memory counters.
/// CPU percent is delta-based: the first sample establishes a baseline, subsequent `metrics()`
/// calls report total process CPU time consumed per wall-clock second (100 == one core).
public final class TelemetryCollector: @unchecked Sendable {
    private struct FrameSample: Sendable, Equatable {
        var timestamp: TimeInterval
        var durationMilliseconds: Double
    }

    private let lock = NSLock()
    private let windowDuration: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private var samples: [FrameSample] = []
    private var playbackState: PlaybackState = .stopped
    private var lastCPUTimeSeconds: TimeInterval?
    private var lastCPUWallTimestamp: TimeInterval?

    public init(windowDuration: TimeInterval = 5.0, now: @escaping @Sendable () -> TimeInterval = { CACurrentMediaTime() }) {
        self.windowDuration = max(0.1, windowDuration)
        self.now = now
    }

    public func recordFrame(durationMilliseconds: Double, timestamp: TimeInterval? = nil) {
        guard durationMilliseconds.isFinite, durationMilliseconds >= 0 else { return }
        let sample = FrameSample(timestamp: timestamp ?? now(), durationMilliseconds: durationMilliseconds)
        lock.lock()
        samples.append(sample)
        samples.sort { $0.timestamp < $1.timestamp }
        pruneLocked()
        lock.unlock()
    }

    public func recordFrame(startedAt: TimeInterval, endedAt: TimeInterval) {
        recordFrame(durationMilliseconds: max(0, endedAt - startedAt) * 1000, timestamp: endedAt)
    }

    public func setPlaybackState(_ state: PlaybackState) {
        lock.lock()
        playbackState = state
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        samples.removeAll()
        playbackState = .stopped
        lastCPUTimeSeconds = nil
        lastCPUWallTimestamp = nil
        lock.unlock()
    }

    public func metrics() -> PerformanceMetrics {
        lock.lock()
        pruneLocked()
        let snapshot = samples
        let state = playbackState
        lock.unlock()

        let durations = snapshot.map(\.durationMilliseconds).sorted()
        let fps = Self.framesPerSecond(for: snapshot)
        let cpu = sampleCPUUsagePercent()
        let memory = Self.physicalMemoryMB()
        return PerformanceMetrics(
            fps: fps,
            frameTimeMsP50: Self.percentile(durations, percentile: 0.50),
            frameTimeMsP95: Self.percentile(durations, percentile: 0.95),
            cpuUsagePercent: cpu,
            memoryMB: memory,
            activePlaybackState: state
        )
    }

    private func pruneLocked() {
        guard let newest = samples.map(\.timestamp).max() else { return }
        let cutoff = newest - windowDuration
        samples.removeAll { $0.timestamp < cutoff }
    }

    private static func framesPerSecond(for samples: [FrameSample]) -> Double {
        guard let first = samples.first, let last = samples.last else { return 0 }
        if samples.count == 1 {
            return first.durationMilliseconds > 0 ? 1000 / first.durationMilliseconds : 0
        }
        let span = last.timestamp - first.timestamp
        guard span > 0 else { return 0 }
        return Double(samples.count - 1) / span
    }

    /// Nearest-rank percentile, deterministic for small test windows.
    public static func percentile(_ values: [Double], percentile: Double) -> Double {
        let sortedValues = values.sorted()
        guard !sortedValues.isEmpty else { return 0 }
        let clampedPercentile = min(1, max(0, percentile))
        let rank = max(1, Int((clampedPercentile * Double(sortedValues.count)).rounded(.up)))
        return sortedValues[min(sortedValues.count - 1, rank - 1)]
    }

    private func sampleCPUUsagePercent() -> Double {
        guard let cpuTime = Self.processCPUTimeSeconds() else { return 0 }
        let wallTime = now()
        lock.lock()
        let previousCPU = lastCPUTimeSeconds
        let previousWall = lastCPUWallTimestamp
        lastCPUTimeSeconds = cpuTime
        lastCPUWallTimestamp = wallTime
        lock.unlock()

        guard let previousCPU, let previousWall else { return 0 }
        let cpuDelta = cpuTime - previousCPU
        let wallDelta = wallTime - previousWall
        guard cpuDelta >= 0, wallDelta > 0 else { return 0 }
        return cpuDelta / wallDelta * 100
    }

    private static func processCPUTimeSeconds() -> TimeInterval? {
        var info = task_thread_times_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_thread_times_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integerPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), integerPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = TimeInterval(info.user_time.seconds) + TimeInterval(info.user_time.microseconds) / 1_000_000
        let system = TimeInterval(info.system_time.seconds) + TimeInterval(info.system_time.microseconds) / 1_000_000
        return user + system
    }

    private static func physicalMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integerPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integerPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }
}
