import CoreGraphics
import Foundation
import KabeAudio
import KabeCore
import KabeDesktop
import KabeScene
import KabeShader
import KabeVideo
import KabeWeb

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

    // MARK: - Phase 3 Runtime Hooks: render / benchmark / run

    private struct RuntimeHookOutput: Encodable {
        let command: String
        let wallpaperID: String
        let title: String
        let type: String
        let directoryPath: String
        let vfsFileCount: Int
        let width: Int?
        let height: Int?
        let frames: Int?
        let fps: Int?
        let display: String?
        let outputPath: String?
        let runtimeStatus: String
        let phase3ModuleHooks: [String]
    }

    static func runRender(args: [String]) throws {
        let opts = try CLIParser.parse(args, valueFlags: ["output", "width", "height", "frames"])
        if opts.help {
            print("Usage: kabe-cli render <wallpaper-dir> --output <png> [--width W] [--height H] [--frames N] [--json]")
            return
        }
        guard let dirPath = opts.positionals.first else {
            throw CLIError.invalidArguments("Missing <wallpaper-dir>. Usage: kabe-cli render <wallpaper-dir> --output <png>")
        }
        guard let outputPath = opts.single("output"), !outputPath.isEmpty else {
            throw CLIError.invalidArguments("Missing required --output <png> option")
        }
        let width = max(1, try opts.intValue("width") ?? 1920)
        let height = max(1, try opts.intValue("height") ?? 1080)
        let frames = max(1, try opts.intValue("frames") ?? 1)

        let prepared = try prepareWallpaper(at: dirPath)

        let payload = RuntimeHookOutput(
            command: "render",
            wallpaperID: prepared.item.id,
            title: prepared.item.project.title,
            type: prepared.item.project.type.rawValue,
            directoryPath: prepared.item.directoryURL.path(percentEncoded: false),
            vfsFileCount: prepared.vfsFileCount,
            width: width,
            height: height,
            frames: frames,
            fps: nil,
            display: nil,
            outputPath: URL(fileURLWithPath: outputPath).standardizedFileURL.path(percentEncoded: false),
            runtimeStatus: "ready_for_phase3_wiring",
            phase3ModuleHooks: [KabeSceneInfo.moduleName]
        )

        if opts.json {
            try emitJSON(payload)
            return
        }

        print("Render Job Prepared (Phase 3 KabeScene Hook)")
        print("  Wallpaper:   \(prepared.displayTitle) (#\(prepared.item.id), \(prepared.item.project.type.rawValue))")
        print("  VFS Files:   \(prepared.vfsFileCount) mounted (+ BuiltinAssetsProvider)")
        print("  Resolution:  \(width) x \(height) (\(frames) frame\(frames == 1 ? "" : "s"))")
        print("  Output PNG:  \(payload.outputPath ?? outputPath)")
        print("  Status:      Arguments & VFS verified; awaiting Phase 3 \(KabeSceneInfo.moduleName) headless Metal renderer.")
    }

    static func runBenchmark(args: [String]) throws {
        let opts = try CLIParser.parse(args, valueFlags: ["frames", "width", "height"])
        if opts.help {
            print("Usage: kabe-cli benchmark <wallpaper-dir> [--frames N] [--width W] [--height H] [--json]")
            return
        }
        guard let dirPath = opts.positionals.first else {
            throw CLIError.invalidArguments("Missing <wallpaper-dir>. Usage: kabe-cli benchmark <wallpaper-dir> [--frames N]")
        }
        let frames = max(1, try opts.intValue("frames") ?? 300)
        let width = max(1, try opts.intValue("width") ?? 1920)
        let height = max(1, try opts.intValue("height") ?? 1080)

        let prepared = try prepareWallpaper(at: dirPath)

        let payload = RuntimeHookOutput(
            command: "benchmark",
            wallpaperID: prepared.item.id,
            title: prepared.item.project.title,
            type: prepared.item.project.type.rawValue,
            directoryPath: prepared.item.directoryURL.path(percentEncoded: false),
            vfsFileCount: prepared.vfsFileCount,
            width: width,
            height: height,
            frames: frames,
            fps: nil,
            display: nil,
            outputPath: nil,
            runtimeStatus: "ready_for_phase3_wiring",
            phase3ModuleHooks: [KabeSceneInfo.moduleName]
        )

        if opts.json {
            try emitJSON(payload)
            return
        }

        print("Benchmark Job Prepared (Phase 3 KabeScene Hook)")
        print("  Wallpaper:   \(prepared.displayTitle) (#\(prepared.item.id), \(prepared.item.project.type.rawValue))")
        print("  VFS Files:   \(prepared.vfsFileCount) mounted (+ BuiltinAssetsProvider)")
        print("  Target:      \(frames) frames @ \(width) x \(height)")
        print("  Status:      Arguments & VFS verified; awaiting Phase 3 \(KabeSceneInfo.moduleName) frame-time profiler.")
    }

    static func runRun(args: [String]) throws {
        let opts = try CLIParser.parse(args, valueFlags: ["display", "fps"])
        if opts.help {
            print("Usage: kabe-cli run <wallpaper-dir> [--display ID] [--fps N] [--json]")
            return
        }
        guard let dirPath = opts.positionals.first else {
            throw CLIError.invalidArguments("Missing <wallpaper-dir>. Usage: kabe-cli run <wallpaper-dir> [--display ID] [--fps N]")
        }
        let display = opts.single("display") ?? "primary"
        let fps = max(1, try opts.intValue("fps") ?? 60)

        let prepared = try prepareWallpaper(at: dirPath)

        let payload = RuntimeHookOutput(
            command: "run",
            wallpaperID: prepared.item.id,
            title: prepared.item.project.title,
            type: prepared.item.project.type.rawValue,
            directoryPath: prepared.item.directoryURL.path(percentEncoded: false),
            vfsFileCount: prepared.vfsFileCount,
            width: nil,
            height: nil,
            frames: nil,
            fps: fps,
            display: display,
            outputPath: nil,
            runtimeStatus: "ready_for_phase3_wiring",
            phase3ModuleHooks: [KabeDesktopInfo.moduleName, KabeSceneInfo.moduleName, KabeWebInfo.moduleName]
        )

        if opts.json {
            try emitJSON(payload)
            return
        }

        print("Desktop Run Prepared (Phase 3 KabeDesktop Hook)")
        print("  Wallpaper:   \(prepared.displayTitle) (#\(prepared.item.id), \(prepared.item.project.type.rawValue))")
        print("  VFS Files:   \(prepared.vfsFileCount) mounted (+ BuiltinAssetsProvider)")
        print("  Display:     \(display) @ \(fps) FPS")
        print("  Status:      Arguments & VFS verified; awaiting Phase 3 \(KabeDesktopInfo.moduleName) desktop coordinator.")
    }

    private static func prepareWallpaper(at path: String) throws -> (item: WorkshopItem, vfsFileCount: Int, displayTitle: String) {
        let dirURL = URL(fileURLWithPath: path).standardizedFileURL
        let scanner = WorkshopScanner(workshopRoots: [dirURL])
        let item = try scanner.scanItem(at: dirURL)
        let vfs = try scanner.makeRuntimeVFS(for: item, fallbackMounts: [BuiltinAssetsProvider()])
        let files = vfs.listFiles()
        let title = item.project.title.isEmpty ? "Wallpaper #\(item.id)" : item.project.title
        return (item, files.count, title)
    }
}
