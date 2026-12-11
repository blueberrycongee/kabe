import AppKit
import CoreGraphics
import Darwin
import Foundation
import KabeAudio
import KabeCore
import KabeDesktop
import KabeScene
@preconcurrency import QuartzCore

enum RuntimeAndAudioCommands {
    // MARK: - scan

    private struct ScanOutput: Encodable {
        struct ItemSummary: Encodable {
            let id: String
            let title: String
            let type: String
            let propertyCount: Int
            let hasPreview: Bool
            let previewFile: String?
            let sizeBytes: UInt64
            let directoryPath: String
        }

        let roots: [String]
        let count: Int
        let items: [ItemSummary]
    }

    static func runScan(args: [String]) throws {
        let opts = try CLIParser.parse(args)
        if opts.help {
            print("""
            Usage: kabe-cli scan [dir...] [--json]

            Scans the given directories (or default Steam Workshop Wallpaper Engine directories)
            and prints all discovered wallpapers.
            """)
            return
        }

        let roots: [URL]? = opts.positionals.isEmpty
            ? nil
            : opts.positionals.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let scanner = WorkshopScanner(workshopRoots: roots)
        let items = scanner.scan()

        if opts.json {
            try emitJSON(ScanOutput(
                roots: scanner.workshopRoots.map { $0.path(percentEncoded: false) },
                count: items.count,
                items: items.map {
                    ScanOutput.ItemSummary(
                        id: $0.id,
                        title: $0.project.title,
                        type: $0.project.type.rawValue,
                        propertyCount: $0.project.general.properties.count,
                        hasPreview: $0.previewURL != nil,
                        previewFile: $0.previewURL?.lastPathComponent,
                        sizeBytes: $0.sizeBytes,
                        directoryPath: $0.directoryURL.path(percentEncoded: false)
                    )
                }
            ))
            return
        }

        print("Scanned Roots:")
        for root in scanner.workshopRoots {
            let exists = FileManager.default.fileExists(atPath: root.path(percentEncoded: false))
            print("  - \(root.path(percentEncoded: false))\(exists ? "" : " (missing)")")
        }
        print("")
        print("Found \(items.count) wallpaper(s)")
        guard !items.isEmpty else { return }

        print("")
        print("  \(padRight("ID", to: 14)) \(padRight("TYPE", to: 8)) \(padRight("PROPS", to: 6)) \(padRight("PREVIEW", to: 8)) \(padRight("SIZE", to: 10)) TITLE")
        print("  " + String(repeating: "-", count: 84))
        for item in items {
            let title = item.project.title.isEmpty ? "(untitled)" : item.project.title
            let preview = item.previewURL != nil ? "yes" : "no"
            print("  \(padRight(item.id, to: 14)) \(padRight(item.project.type.rawValue, to: 8)) \(padRight(String(item.project.general.properties.count), to: 6)) \(padRight(preview, to: 8)) \(padRight(formatByteSize(item.sizeBytes), to: 10)) \(title)")
        }
    }

    // MARK: - unpack

    private struct UnpackOutput: Encodable {
        let packagePath: String
        let version: String
        let outputDirectory: String
        let extractedFiles: Int
        let totalPayloadBytes: UInt64
    }

    static func runUnpack(args: [String]) throws {
        let opts = try CLIParser.parse(args)
        if opts.help {
            print("Usage: kabe-cli unpack <pkg-file> <output-dir> [--json]")
            return
        }
        guard opts.positionals.count >= 2 else {
            throw CLIError.invalidArguments("Expected <pkg-file> <output-dir>. Usage: kabe-cli unpack <pkg-file> <output-dir>")
        }

        let pkgURL = URL(fileURLWithPath: opts.positionals[0]).standardizedFileURL
        let outURL = URL(fileURLWithPath: opts.positionals[1]).standardizedFileURL

        let archive = try PackageArchive(contentsOf: pkgURL)
        let written = try archive.extractAll(to: outURL)
        let totalBytes = archive.entries.reduce(UInt64(0)) { $0 + UInt64($1.length) }

        if opts.json {
            try emitJSON(UnpackOutput(
                packagePath: pkgURL.path(percentEncoded: false),
                version: archive.version,
                outputDirectory: outURL.path(percentEncoded: false),
                extractedFiles: written.count,
                totalPayloadBytes: totalBytes
            ))
            return
        }

        print("Extracted \(written.count) file(s) (\(formatByteSize(totalBytes))) from \(pkgURL.lastPathComponent) [\(archive.version)]")
        print("Output: \(outURL.path(percentEncoded: false))")
    }

    // MARK: - audio-check

    private struct AudioCheckOutput: Encodable {
        struct BandPeak: Encodable {
            let resolution: Int
            let peakBandIndex: Int
            let frequencyLowHz: Double
            let frequencyHighHz: Double
            let magnitude: Float
        }

        let testSignalHz: Double
        let sampleRate: Double
        let fftSize: Int
        let rmsLeft: Float
        let rmsRight: Float
        let peakAmplitude: Float
        let bandPeaks: [BandPeak]
        let spectrumCheckPassed: Bool
        let systemCaptureState: String
        let screenCapturePermissionGranted: Bool
    }

    static func runAudioCheck(args: [String]) throws {
        let opts = try CLIParser.parse(args)
        if opts.help {
            print("Usage: kabe-cli audio-check [--json]")
            return
        }

        let sampleRate = 48_000.0
        let fftSize = 2_048
        let testFreq = 440.0
        let sampleCount = 4_096

        let analyzer = AudioSpectrumAnalyzer(
            configuration: AudioSpectrumConfiguration(
                sampleRate: sampleRate,
                fftSize: fftSize,
                attackSmoothing: 0.0,
                releaseSmoothing: 0.0,
                gain: 1.0,
                noiseFloor: 0.0001,
                minimumFrequency: 20.0
            )
        )

        var mono = [Float](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * testFreq * Double(i) / sampleRate
            mono[i] = Float(0.8 * sin(phase))
        }
        let snapshot = analyzer.processStereoPCM(left: mono, right: mono)

        func peakSummary(bands: [Float]) -> AudioCheckOutput.BandPeak {
            var bestIdx = 0
            var bestVal: Float = -1
            for (idx, val) in bands.enumerated() where val > bestVal {
                bestVal = val
                bestIdx = idx
            }
            let minF = 20.0
            let maxF = sampleRate / 2.0
            let ratio = maxF / minF
            let low = minF * pow(ratio, Double(bestIdx) / Double(bands.count))
            let high = minF * pow(ratio, Double(bestIdx + 1) / Double(bands.count))
            return AudioCheckOutput.BandPeak(
                resolution: bands.count,
                peakBandIndex: bestIdx,
                frequencyLowHz: low,
                frequencyHighHz: high,
                magnitude: bestVal
            )
        }

        let peaks = [
            peakSummary(bands: snapshot.left16),
            peakSummary(bands: snapshot.left32),
            peakSummary(bands: snapshot.left64),
        ]
        let passed = peaks.allSatisfy { peak in
            peak.magnitude > 0.1 && testFreq >= peak.frequencyLowHz * 0.85 && testFreq <= peak.frequencyHighHz * 1.15
        }

        let monitoring = AudioMonitoringService(analyzer: analyzer)
        let captureStateText = String(describing: monitoring.captureState)
        let hasPermission = CGPreflightScreenCaptureAccess()

        if opts.json {
            try emitJSON(AudioCheckOutput(
                testSignalHz: testFreq,
                sampleRate: sampleRate,
                fftSize: fftSize,
                rmsLeft: snapshot.rmsLeft,
                rmsRight: snapshot.rmsRight,
                peakAmplitude: snapshot.peak,
                bandPeaks: peaks,
                spectrumCheckPassed: passed,
                systemCaptureState: captureStateText,
                screenCapturePermissionGranted: hasPermission
            ))
            if !passed {
                throw CLIError.executionFailed("440Hz FFT peak verification failed")
            }
            return
        }

        print("Kabe Audio Self-Check")
        print("  Test Signal:         \(Int(testFreq)) Hz stereo sine @ \(Int(sampleRate)) Hz (FFT \(fftSize))")
        print(String(format: "  Measured RMS (L/R):  %.4f / %.4f (Peak: %.4f)", snapshot.rmsLeft, snapshot.rmsRight, snapshot.peak))
        for p in peaks {
            print(String(
                format: "  %2d-Band Peak:        band #%2d [%.1f – %.1f Hz] = %.4f",
                p.resolution, p.peakBandIndex, p.frequencyLowHz, p.frequencyHighHz, p.magnitude
            ))
        }
        print("  FFT Verification:    \(passed ? "PASS" : "FAIL")")
        print("  System Capture:      state=\(captureStateText), screenCaptureAccess=\(hasPermission ? "granted" : "not-granted")")

        if !passed {
            throw CLIError.executionFailed("440Hz FFT peak verification failed")
        }
    }

    // MARK: - Metal runtime

    private static func wallpaper(_ opts: ParsedOptions) throws -> (project: WallpaperProject, directory: URL, assets: URL?) {
        guard opts.positionals.count == 1, let path = opts.positionals.first else {
            throw CLIError.invalidArguments("Expected one <wallpaper-dir>")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let assets = opts.single("assets").map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let assets, (try? assets.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            throw CLIError.invalidArguments("--assets is not a directory: \(assets.path)")
        }
        return (try WallpaperProject(contentsOf: directory.appendingPathComponent("project.json")), directory, assets)
    }

    @MainActor private static func headless(_ opts: ParsedOptions) async throws -> HeadlessSceneRenderer {
        let (project, directory, assets) = try wallpaper(opts)
        guard project.type == .scene else { throw CLIError.invalidArguments("Expected a scene wallpaper, got \(project.type.rawValue)") }
        let vfs = try WallpaperResourceProvider.directory(directory).makeRuntimeVFS(assetsPath: assets)
        return try await HeadlessSceneRenderer(vfs: vfs, scenePath: project.file, width: opts.intValue("width") ?? 1920,
                                               height: opts.intValue("height") ?? 1080)
    }

    private struct RenderOutput: Encodable {
        let width, height, frames: Int
        let elapsedSeconds: Double
        let outputPath, device: String
    }

    @MainActor static func runRender(args: [String]) async throws {
        let opts = try CLIParser.parse(args, valueFlags: ["output", "width", "height", "frames", "delta", "assets"], booleanFlags: ["realtime"])
        if opts.help {
            print("Usage: kabe-cli render <wallpaper-dir> --output <png> [--width W] [--height H] [--frames N] [--delta DT] [--realtime] [--assets DIR] [--json]")
            return
        }
        guard let outputPath = opts.single("output"), !outputPath.isEmpty else {
            throw CLIError.invalidArguments("Missing required --output <png> option")
        }
        let frames = try opts.intValue("frames") ?? 1
        let delta = try opts.doubleValue("delta") ?? 1 / 60
        let realtime = opts.single("realtime") != nil
        guard frames > 0, delta.isFinite, delta >= 0 else { throw CLIError.invalidArguments("Invalid frame count or delta") }
        let renderer = try await headless(opts)
        let start = CACurrentMediaTime()
        let deviceName: String
        if realtime {
            var lastDevice = renderer.renderer.device.name
            for _ in 0..<frames {
                let frameStart = CACurrentMediaTime()
                let step = try renderer.render(frames: 1, deltaTime: delta)
                lastDevice = step.deviceName
                let remaining = delta - (CACurrentMediaTime() - frameStart)
                if remaining > 0 {
                    try await Task.sleep(for: .seconds(remaining))
                }
            }
            deviceName = lastDevice
        } else {
            deviceName = try renderer.render(frames: frames, deltaTime: delta).deviceName
        }
        let url = URL(fileURLWithPath: outputPath)
        try renderer.writePNG(to: url)
        for warning in renderer.renderer.runtimeWarnings {
            fputs("[kabe warning] \(warning)\n", stderr)
        }
        let output = RenderOutput(width: renderer.width, height: renderer.height, frames: frames,
                                  elapsedSeconds: CACurrentMediaTime() - start, outputPath: url.path, device: deviceName)
        if opts.json { try emitJSON(output) } else {
            print(String(format: "%dx%d, %d frame(s) in %.3f s -> %@", output.width, output.height, frames, output.elapsedSeconds, url.path))
        }
    }

    private struct BenchmarkOutput: Encodable {
        let device: String
        let width, height, frames: Int
        let averageFPS, cpuP50Ms, cpuP95Ms, gpuP50Ms, gpuP95Ms, wallSeconds, physicalMemoryMB: Double
    }

    @MainActor static func runBenchmark(args: [String]) async throws {
        let opts = try CLIParser.parse(args, valueFlags: ["frames", "width", "height", "assets"])
        if opts.help {
            print("Usage: kabe-cli benchmark <wallpaper-dir> [--frames N] [--width W] [--height H] [--assets DIR] [--json]")
            return
        }
        let frames = try opts.intValue("frames") ?? 300
        guard frames > 0 else { throw CLIError.invalidArguments("--frames must be positive") }
        let renderer = try await headless(opts)
        let start = CACurrentMediaTime()
        let result = try renderer.render(frames: frames)
        let elapsed = CACurrentMediaTime() - start
        let cpu = result.frames.map(\.cpuMilliseconds), gpu = result.frames.map(\.gpuMilliseconds)
        let percentile = TelemetryCollector.percentile
        let output = BenchmarkOutput(device: result.deviceName, width: renderer.width, height: renderer.height,
                                     frames: frames, averageFPS: Double(frames) / elapsed,
                                     cpuP50Ms: percentile(cpu, 0.5), cpuP95Ms: percentile(cpu, 0.95),
                                     gpuP50Ms: percentile(gpu, 0.5), gpuP95Ms: percentile(gpu, 0.95),
                                     wallSeconds: elapsed, physicalMemoryMB: TelemetryCollector.physicalMemoryMB())
        if opts.json { try emitJSON(output) } else {
            print("\(result.deviceName), \(output.width)x\(output.height), \(frames) frames")
            print(String(format: "%.2f FPS | CPU P50/P95 %.3f/%.3f ms | GPU P50/P95 %.3f/%.3f ms | %.3f s wall | %.1f MB",
                         output.averageFPS, output.cpuP50Ms, output.cpuP95Ms, output.gpuP50Ms, output.gpuP95Ms,
                         elapsed, output.physicalMemoryMB))
        }
    }

    @MainActor static func runRun(args: [String]) throws {
        let opts = try CLIParser.parse(args, valueFlags: ["display", "fps", "duration", "assets"])
        if opts.help {
            print("Usage: kabe-cli run <wallpaper-dir> [--display ID|main] [--fps N] [--duration SECONDS] [--assets DIR]")
            return
        }
        let (project, directory, assets) = try wallpaper(opts)
        let fps = try opts.intValue("fps") ?? 60
        let duration = try opts.doubleValue("duration")
        guard fps > 0 else { throw CLIError.invalidArguments("--fps must be positive") }
        if let duration, !duration.isFinite || duration <= 0 { throw CLIError.invalidArguments("--duration must be positive and finite") }
        guard CGSessionCopyCurrentDictionary() != nil else { throw CLIError.executionFailed("No desktop session") }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let display = opts.single("display") ?? "main"
        let id = display == "main" ? CGMainDisplayID() : UInt32(display)
        guard let screen = DisplayDescriptor.enumerateScreens().first(where: { $0.id.rawValue == id }) else {
            throw CLIError.invalidArguments("Display not found: \(display)")
        }
        let coordinator = DesktopWallpaperCoordinator(
            windowManager: DesktopWindowManager(displays: [screen], observesScreenParameterChanges: false), assetsPath: assets)
        defer { coordinator.teardown() }
        var policy = PowerPolicy.balanced
        policy.targetFPS = fps
        coordinator.updatePowerPolicy(policy)

        func finish() {
            app.stop(nil)
            // stop() is observed after the next event, even on an otherwise idle desktop.
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                             timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(wake, atStart: true)
            }
        }
        let previous = signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { finish() }
        interrupt.resume()
        defer { interrupt.cancel(); signal(SIGINT, previous) }

        var failure: Error?
        let playback = Task { @MainActor in
            do {
                try await coordinator.loadWallpaper(project: project, resourceProvider: .directory(directory), for: screen.id)
                coordinator.start()
                if opts.json {
                    try emitJSON(["display": screen.id.description, "type": project.type.rawValue, "status": "loaded"])
                } else {
                    print("Loaded \(project.type.rawValue) on display \(screen.id) (target \(fps) FPS)")
                }
                if let duration {
                    try await Task.sleep(for: .seconds(duration))
                    finish()
                }
            } catch {
                failure = error
                finish()
            }
        }
        app.run()
        playback.cancel()
        if let failure { throw failure }
    }
}
