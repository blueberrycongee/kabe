import Darwin
import Foundation
import KabeAssets
import KabeCore
import KabeDesktop
import KabeScene
@preconcurrency import QuartzCore

enum AuditCommand {
    struct AuditItem: Encodable {
        let id: String
        let title: String
        let type: String
        let directoryPath: String
        let entryFile: String
        let sizeBytes: UInt64
        let propertyCount: Int
        let hasPreview: Bool
        let previewPath: String?
        let status: String
        let error: String?
        let renderedImagePath: String?
        let width: Int?
        let height: Int?
        let framesRendered: Int?
        let deltaSeconds: Double?
        let hasEmbeddedVideo: Bool?
        let realtimeMode: Bool?
        let wallSeconds: Double?
        let averageFPS: Double?
        let cpuP50Ms: Double?
        let cpuP95Ms: Double?
        let gpuP50Ms: Double?
        let gpuP95Ms: Double?
        let physicalMemoryMB: Double?
        let averageLuma: Double?
        let lumaStdDev: Double?
        let nonBlackCoverage: Double?
        let flatFrameFlagged: Bool?
        let warningCount: Int?
        let runtimeWarnings: [String]?
        let scriptErrorCount: Int?
        let scriptErrors: [String]?
    }

    struct AuditReport: Encodable {
        let generatedAt: String
        let rootPath: String
        let outputDirectory: String
        let width: Int
        let height: Int
        let requestedFrames: Int?
        let realtimeVideoFlag: Bool
        let device: String?
        let totalCount: Int
        let sceneCount: Int
        let videoCount: Int
        let webCount: Int
        let otherCount: Int
        let passedSceneCount: Int
        let flaggedSceneCount: Int
        let failedSceneCount: Int
        let items: [AuditItem]
    }

    @MainActor
    static func run(args: [String]) async throws {
        let opts = try CLIParser.parse(
            args,
            valueFlags: ["output-dir", "frames", "width", "height", "assets"],
            booleanFlags: ["realtime-video"]
        )
        if opts.help {
            printUsage()
            return
        }

        guard opts.positionals.count == 1, let rawRoot = opts.positionals.first else {
            throw CLIError.invalidArguments(
                "Expected <dir-or-root>. Usage: kabe-cli audit <dir-or-root> --output-dir <dir> [--frames N] [--width W] [--height H] [--realtime-video] [--assets DIR] [--json]"
            )
        }
        guard let rawOutDir = opts.single("output-dir"), !rawOutDir.isEmpty else {
            throw CLIError.invalidArguments("Missing required --output-dir <dir> option")
        }

        let width = try opts.intValue("width") ?? 960
        let height = try opts.intValue("height") ?? 540
        let requestedFrames = try opts.intValue("frames")
        let realtimeVideoFlag = opts.single("realtime-video") != nil
        guard width > 0, height > 0 else {
            throw CLIError.invalidArguments("--width and --height must be positive integers")
        }
        if let requestedFrames, requestedFrames <= 0 {
            throw CLIError.invalidArguments("--frames must be positive")
        }

        let assetsURL = opts.single("assets").map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        if let assetsURL, (try? assetsURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            throw CLIError.invalidArguments("--assets is not a directory: \(assetsURL.path(percentEncoded: false))")
        }

        let rootURL = URL(fileURLWithPath: rawRoot, isDirectory: true).standardizedFileURL
        guard FileManager.default.fileExists(atPath: rootURL.path(percentEncoded: false)) else {
            throw CLIError.invalidArguments("Path does not exist: \(rootURL.path(percentEncoded: false))")
        }

        let outputDirURL = URL(fileURLWithPath: rawOutDir, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: outputDirURL, withIntermediateDirectories: true)

        let discovered = try discoverWallpapers(at: rootURL)
        var auditedItems: [AuditItem] = []
        auditedItems.reserveCapacity(discovered.count)

        var detectedDevice: String?
        var sceneCount = 0
        var videoCount = 0
        var webCount = 0
        var otherCount = 0
        var passedScenes = 0
        var flaggedScenes = 0
        var failedScenes = 0

        for item in discovered {
            switch item.project.type {
            case .scene:
                sceneCount += 1
                let (result, deviceName) = await auditSceneItem(
                    item,
                    outputDirURL: outputDirURL,
                    width: width,
                    height: height,
                    requestedFrames: requestedFrames,
                    realtimeVideoFlag: realtimeVideoFlag,
                    assetsURL: assetsURL
                )
                if detectedDevice == nil, let deviceName {
                    detectedDevice = deviceName
                }
                switch result.status {
                case "ok": passedScenes += 1
                case "flagged": flaggedScenes += 1
                default: failedScenes += 1
                }
                auditedItems.append(result)
            case .video:
                videoCount += 1
                auditedItems.append(catalogOnlyItem(item))
            case .web:
                webCount += 1
                auditedItems.append(catalogOnlyItem(item))
            default:
                otherCount += 1
                auditedItems.append(catalogOnlyItem(item))
            }
        }

        let formatter = ISO8601DateFormatter()
        let report = AuditReport(
            generatedAt: formatter.string(from: Date()),
            rootPath: rootURL.path(percentEncoded: false),
            outputDirectory: outputDirURL.path(percentEncoded: false),
            width: width,
            height: height,
            requestedFrames: requestedFrames,
            realtimeVideoFlag: realtimeVideoFlag,
            device: detectedDevice,
            totalCount: auditedItems.count,
            sceneCount: sceneCount,
            videoCount: videoCount,
            webCount: webCount,
            otherCount: otherCount,
            passedSceneCount: passedScenes,
            flaggedSceneCount: flaggedScenes,
            failedSceneCount: failedScenes,
            items: auditedItems
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let jsonData = try encoder.encode(report)
        let auditJSONURL = outputDirURL.appendingPathComponent("audit.json")
        try jsonData.write(to: auditJSONURL, options: .atomic)

        if opts.json {
            if let text = String(data: jsonData, encoding: .utf8) {
                print(text)
            }
        } else {
            printSummary(report, auditJSONURL: auditJSONURL)
        }
    }

    private static func printUsage() {
        print("""
        Usage: kabe-cli audit <dir-or-root> --output-dir <dir> [--frames N] [--width W] [--height H] [--realtime-video] [--assets DIR] [--json]

        Batch-audits wallpapers under <dir-or-root> (or a single wallpaper directory containing project.json).
        For every .scene wallpaper, renders frames via Metal HeadlessSceneRenderer, saves <output-dir>/<id>.png,
        measures CPU/GPU P50/P95 ms, physical memory, runtime/script warnings, and frame luma statistics.
        Writes <output-dir>/audit.json and prints a summary table.

        OPTIONS:
          --output-dir <dir>    Directory where rendered PNGs and audit.json are written (required)
          --frames N            Override frame count per scene (default: 10, or 45 in realtime video mode)
          --width W             Render width in pixels (default: 960)
          --height H            Render height in pixels (default: 540)
          --realtime-video      Force realtime 45-frame (0.033s) pacing for all scenes (auto-enabled for scenes with embedded video textures)
          --assets DIR          Optional Steam Wallpaper Engine assets directory
          --json                Emit machine-readable audit JSON to stdout
        """)
    }

    private static func discoverWallpapers(at rootURL: URL) throws -> [WorkshopItem] {
        let scanner = WorkshopScanner(workshopRoots: [rootURL])
        let directProject = rootURL.appendingPathComponent("project.json")
        if FileManager.default.fileExists(atPath: directProject.path(percentEncoded: false)) {
            return [try scanner.scanItem(at: rootURL)]
        }
        return scanner.scan()
    }

    private static func catalogOnlyItem(_ item: WorkshopItem) -> AuditItem {
        AuditItem(
            id: item.id,
            title: item.project.title,
            type: item.project.type.rawValue,
            directoryPath: item.directoryURL.path(percentEncoded: false),
            entryFile: item.project.file,
            sizeBytes: item.sizeBytes,
            propertyCount: item.project.general.properties.count,
            hasPreview: item.previewURL != nil,
            previewPath: item.previewURL?.path(percentEncoded: false),
            status: "catalog-only",
            error: nil,
            renderedImagePath: nil,
            width: nil,
            height: nil,
            framesRendered: nil,
            deltaSeconds: nil,
            hasEmbeddedVideo: nil,
            realtimeMode: nil,
            wallSeconds: nil,
            averageFPS: nil,
            cpuP50Ms: nil,
            cpuP95Ms: nil,
            gpuP50Ms: nil,
            gpuP95Ms: nil,
            physicalMemoryMB: nil,
            averageLuma: nil,
            lumaStdDev: nil,
            nonBlackCoverage: nil,
            flatFrameFlagged: nil,
            warningCount: nil,
            runtimeWarnings: nil,
            scriptErrorCount: nil,
            scriptErrors: nil
        )
    }

    @MainActor
    private static func auditSceneItem(
        _ item: WorkshopItem,
        outputDirURL: URL,
        width: Int,
        height: Int,
        requestedFrames: Int?,
        realtimeVideoFlag: Bool,
        assetsURL: URL?
    ) async -> (AuditItem, String?) {
        let safeID = sanitizeFilename(item.id)
        let pngURL = outputDirURL.appendingPathComponent("\(safeID).png")
        let previewPath = item.previewURL?.path(percentEncoded: false)

        do {
            let vfs = try WallpaperResourceProvider.directory(item.directoryURL).makeRuntimeVFS(assetsPath: assetsURL)
            let hasEmbeddedVideo = detectEmbeddedVideoTexture(in: item.directoryURL, vfs: vfs)
            let useRealtime = realtimeVideoFlag || hasEmbeddedVideo
            let frameCount = requestedFrames ?? (useRealtime ? 45 : 10)
            let delta = useRealtime ? 0.033 : (1.0 / 60.0)

            let renderer = try await HeadlessSceneRenderer(
                vfs: vfs,
                scenePath: item.project.file,
                width: width,
                height: height
            )
            defer {
                renderer.renderer.teardown()
                malloc_zone_pressure_relief(malloc_default_zone(), 0)
            }

            let deviceName = renderer.renderer.device.name
            let start = CACurrentMediaTime()
            var timings: [SceneFrameTiming] = []
            timings.reserveCapacity(frameCount)

            if useRealtime {
                for _ in 0..<frameCount {
                    let frameStart = CACurrentMediaTime()
                    let step = try renderer.render(frames: 1, deltaTime: delta)
                    timings.append(contentsOf: step.frames)
                    let remaining = delta - (CACurrentMediaTime() - frameStart)
                    if remaining > 0 {
                        try await Task.sleep(for: .seconds(remaining))
                    }
                }
            } else {
                let result = try renderer.render(frames: frameCount, deltaTime: delta)
                timings = result.frames
            }

            let wallSeconds = max(1e-6, CACurrentMediaTime() - start)
            try renderer.writePNG(to: pngURL)

            let rgba = renderer.readRGBA()
            let lumaStats = computeLumaStats(rgba: rgba, width: width, height: height)
            let flatFlagged = lumaStats.stdDev < 2.0

            let cpu = timings.map(\.cpuMilliseconds)
            let gpu = timings.map(\.gpuMilliseconds)
            let cpuP50 = TelemetryCollector.percentile(cpu, percentile: 0.50)
            let cpuP95 = TelemetryCollector.percentile(cpu, percentile: 0.95)
            let gpuP50 = TelemetryCollector.percentile(gpu, percentile: 0.50)
            let gpuP95 = TelemetryCollector.percentile(gpu, percentile: 0.95)
            let memoryMB = TelemetryCollector.physicalMemoryMB()

            let warnings = renderer.renderer.runtimeWarnings
            let scriptErrors = warnings.filter { isScriptError($0) }
            let avgFPS: Double
            if useRealtime {
                let meanFrameMs = max(0.001, (cpu.reduce(0, +) / Double(max(1, cpu.count))) + (gpu.reduce(0, +) / Double(max(1, gpu.count))))
                avgFPS = 1000.0 / meanFrameMs
            } else {
                avgFPS = Double(frameCount) / wallSeconds
            }

            let audited = AuditItem(
                id: item.id,
                title: item.project.title,
                type: item.project.type.rawValue,
                directoryPath: item.directoryURL.path(percentEncoded: false),
                entryFile: item.project.file,
                sizeBytes: item.sizeBytes,
                propertyCount: item.project.general.properties.count,
                hasPreview: item.previewURL != nil,
                previewPath: previewPath,
                status: flatFlagged ? "flagged" : "ok",
                error: nil,
                renderedImagePath: pngURL.path(percentEncoded: false),
                width: width,
                height: height,
                framesRendered: frameCount,
                deltaSeconds: delta,
                hasEmbeddedVideo: hasEmbeddedVideo,
                realtimeMode: useRealtime,
                wallSeconds: wallSeconds,
                averageFPS: avgFPS,
                cpuP50Ms: cpuP50,
                cpuP95Ms: cpuP95,
                gpuP50Ms: gpuP50,
                gpuP95Ms: gpuP95,
                physicalMemoryMB: memoryMB,
                averageLuma: lumaStats.mean,
                lumaStdDev: lumaStats.stdDev,
                nonBlackCoverage: lumaStats.nonBlackCoverage,
                flatFrameFlagged: flatFlagged,
                warningCount: warnings.count,
                runtimeWarnings: warnings,
                scriptErrorCount: scriptErrors.count,
                scriptErrors: scriptErrors
            )
            return (audited, deviceName)
        } catch {
            malloc_zone_pressure_relief(malloc_default_zone(), 0)
            let failed = AuditItem(
                id: item.id,
                title: item.project.title,
                type: item.project.type.rawValue,
                directoryPath: item.directoryURL.path(percentEncoded: false),
                entryFile: item.project.file,
                sizeBytes: item.sizeBytes,
                propertyCount: item.project.general.properties.count,
                hasPreview: item.previewURL != nil,
                previewPath: previewPath,
                status: "error",
                error: error.localizedDescription,
                renderedImagePath: nil,
                width: width,
                height: height,
                framesRendered: 0,
                deltaSeconds: nil,
                hasEmbeddedVideo: nil,
                realtimeMode: nil,
                wallSeconds: nil,
                averageFPS: nil,
                cpuP50Ms: nil,
                cpuP95Ms: nil,
                gpuP50Ms: nil,
                gpuP95Ms: nil,
                physicalMemoryMB: TelemetryCollector.physicalMemoryMB(),
                averageLuma: nil,
                lumaStdDev: nil,
                nonBlackCoverage: nil,
                flatFrameFlagged: nil,
                warningCount: nil,
                runtimeWarnings: nil,
                scriptErrorCount: nil,
                scriptErrors: nil
            )
            return (failed, nil)
        }
    }

    private static func isScriptError(_ warning: String) -> Bool {
        let lower = warning.lowercased()
        return lower.contains("script")
            || lower.contains("javascript")
            || lower.contains("referenceerror")
            || lower.contains("typeerror")
            || lower.contains("syntaxerror")
            || lower.contains("js:")
    }

    private struct LumaStats {
        let mean: Double
        let stdDev: Double
        let nonBlackCoverage: Double
    }

    private static func computeLumaStats(rgba: Data, width: Int, height: Int) -> LumaStats {
        let pixelCount = width * height
        guard pixelCount > 0, rgba.count >= pixelCount * 4 else {
            return LumaStats(mean: 0, stdDev: 0, nonBlackCoverage: 0)
        }
        var sum = 0.0
        var sumSq = 0.0
        var nonBlack = 0
        rgba.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<pixelCount {
                let offset = i &* 4
                let r = Double(ptr[offset])
                let g = Double(ptr[offset + 1])
                let b = Double(ptr[offset + 2])
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                sum += luma
                sumSq += luma * luma
                if ptr[offset] > 5 || ptr[offset + 1] > 5 || ptr[offset + 2] > 5 {
                    nonBlack += 1
                }
            }
        }
        let n = Double(pixelCount)
        let mean = sum / n
        let variance = max(0.0, (sumSq / n) - (mean * mean))
        return LumaStats(
            mean: mean,
            stdDev: sqrt(variance),
            nonBlackCoverage: Double(nonBlack) / n
        )
    }

    /// Fast header-only detection for embedded MP4 video textures inside `.tex` files
    /// or loose video files in the wallpaper directory/VFS without decompressing large textures.
    private static func detectEmbeddedVideoTexture(in directoryURL: URL, vfs: any VirtualFileSystem) -> Bool {
        let videoExtensions: Set<String> = ["mp4", "webm", "mov", "m4v"]
        let allFiles = vfs.listFiles(prefix: "")
        for file in allFiles {
            let ext = (file as NSString).pathExtension.lowercased()
            if videoExtensions.contains(ext) {
                return true
            }
        }

        // Fast-check loose .tex files on disk by reading only their 68-byte header.
        let texFiles = allFiles.filter { $0.lowercased().hasSuffix(".tex") }
        for relPath in texFiles {
            let diskURL = directoryURL.appendingPathComponent(relPath)
            if let handle = try? FileHandle(forReadingFrom: diskURL) {
                defer { try? handle.close() }
                if let header = try? handle.read(upToCount: 68), isVideoTexHeader(header) {
                    return true
                }
            }
        }

        // Fast-check packaged .tex files inside scene.pkg / gifscene.pkg without reading full payload.
        for pkgName in ["scene.pkg", "gifscene.pkg"] {
            let pkgURL = directoryURL.appendingPathComponent(pkgName)
            guard FileManager.default.fileExists(atPath: pkgURL.path(percentEncoded: false)),
                  let archive = try? PackageArchive(contentsOf: pkgURL),
                  let handle = try? FileHandle(forReadingFrom: pkgURL)
            else { continue }
            defer { try? handle.close() }
            for entry in archive.entries where entry.path.lowercased().hasSuffix(".tex") {
                let offset = UInt64(archive.dataStartOffset) + UInt64(entry.offset)
                if (try? handle.seek(toOffset: offset)) != nil,
                   let header = try? handle.read(upToCount: 68),
                   isVideoTexHeader(header) {
                    return true
                }
            }
        }

        return false
    }

    /// Parses the fixed 67-byte TEXV/TEXI/TEXB header matching TexParser.parse() semantics.
    private static func isVideoTexHeader(_ data: Data) -> Bool {
        guard data.count >= 67 else { return false }
        let bytes = [UInt8](data)
        // Verify TEXV (0..3), TEXI (9..12), TEXB (46..49)
        guard bytes[0] == 0x54, bytes[1] == 0x45, bytes[2] == 0x58, bytes[3] == 0x56,
              bytes[9] == 0x54, bytes[10] == 0x45, bytes[11] == 0x58, bytes[12] == 0x49,
              bytes[46] == 0x54, bytes[47] == 0x45, bytes[48] == 0x58, bytes[49] == 0x42
        else { return false }

        // TEXB container version ASCII digits at 50..53 (e.g. "0004")
        guard bytes[50] == 0x30, bytes[51] == 0x30, bytes[52] == 0x30, bytes[53] == 0x34 else {
            return false
        }

        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }

        let flags = TexFlags(rawValue: readUInt32LE(22))
        let fif = Int32(bitPattern: readUInt32LE(59))
        let videoFlag = readUInt32LE(63)
        return fif == 35 || videoFlag == 1 || flags.contains(.video) || flags.contains(.videoTexture)
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "wallpaper" : result
    }

    private static func printSummary(_ report: AuditReport, auditJSONURL: URL) {
        print("Kabe Parity & Compatibility Audit")
        print("  Root:    \(report.rootPath)")
        print("  Output:  \(report.outputDirectory)")
        if let device = report.device {
            print("  Device:  \(device) (\(report.width)x\(report.height))")
        }
        print("  Catalog: \(report.totalCount) total (\(report.sceneCount) scene, \(report.videoCount) video, \(report.webCount) web)")
        print("  Scenes:  \(report.passedSceneCount) ok, \(report.flaggedSceneCount) flagged, \(report.failedSceneCount) error")
        print("")
        print(
            "  \(padRight("ID", to: 18)) \(padRight("TYPE", to: 6)) \(padRight("STATUS", to: 12)) "
                + "\(padRight("CPU P50/P95", to: 14)) \(padRight("GPU P50/P95", to: 14)) "
                + "\(padRight("MEM", to: 8)) \(padRight("LUMA(STD)", to: 12)) \(padRight("WARN", to: 5)) TITLE"
        )
        print("  " + String(repeating: "-", count: 118))
        for item in report.items {
            let title = item.title.isEmpty ? "(untitled)" : String(item.title.prefix(28))
            if item.type == "scene", item.status != "error" {
                let cpuStr = String(format: "%.2f/%.2f", item.cpuP50Ms ?? 0, item.cpuP95Ms ?? 0)
                let gpuStr = String(format: "%.2f/%.2f", item.gpuP50Ms ?? 0, item.gpuP95Ms ?? 0)
                let memStr = String(format: "%.0fMB", item.physicalMemoryMB ?? 0)
                let lumaStr = String(format: "%.1f(%.1f)", item.averageLuma ?? 0, item.lumaStdDev ?? 0)
                let warnStr = "\(item.warningCount ?? 0)"
                let statusStr = (item.hasEmbeddedVideo == true ? "\(item.status)*" : item.status)
                print(
                    "  \(padRight(item.id, to: 18)) \(padRight(item.type, to: 6)) \(padRight(statusStr, to: 12)) "
                        + "\(padRight(cpuStr, to: 14)) \(padRight(gpuStr, to: 14)) "
                        + "\(padRight(memStr, to: 8)) \(padRight(lumaStr, to: 12)) \(padRight(warnStr, to: 5)) \(title)"
                )
            } else if item.status == "error" {
                let errPreview = String((item.error ?? "unknown error").prefix(44))
                print(
                    "  \(padRight(item.id, to: 18)) \(padRight(item.type, to: 6)) \(padRight("ERROR", to: 12)) "
                        + "\(padRight("-", to: 14)) \(padRight("-", to: 14)) "
                        + "\(padRight("-", to: 8)) \(padRight("-", to: 12)) \(padRight("-", to: 5)) \(title) [\(errPreview)]"
                )
            } else {
                let previewTag = item.hasPreview ? "preview" : "no-prev"
                print(
                    "  \(padRight(item.id, to: 18)) \(padRight(item.type, to: 6)) \(padRight("catalog", to: 12)) "
                        + "\(padRight("-", to: 14)) \(padRight("-", to: 14)) "
                        + "\(padRight("-", to: 8)) \(padRight(previewTag, to: 12)) \(padRight("-", to: 5)) \(title)"
                )
            }
        }
        print("")
        print("Wrote \(auditJSONURL.path(percentEncoded: false))")
    }
}
