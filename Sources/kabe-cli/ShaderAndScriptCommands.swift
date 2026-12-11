import Foundation
import KabeCore
import KabeScript
import KabeShader
@preconcurrency import Metal

enum ShaderAndScriptCommands {
    // MARK: - list-builtin-effects

    private struct BuiltinEffectsOutput: Encodable {
        let effectCount: Int
        let effects: [String]
        let baseShaders: [String]
    }

    static func runListBuiltinEffects(args: [String]) throws {
        let opts = try CLIParser.parse(args)
        if opts.help {
            print("Usage: kabe-cli list-builtin-effects [--json]")
            return
        }
        let effects = BuiltinAssetsProvider.effectNames
        let baseShaders = BuiltinAssetsProvider.baseShaders

        if opts.json {
            try emitJSON(BuiltinEffectsOutput(
                effectCount: effects.count,
                effects: effects,
                baseShaders: baseShaders
            ))
            return
        }

        print("Built-in Compatible Effects (\(effects.count)):")
        for (index, name) in effects.enumerated() {
            print(String(format: "  %2d. %-24@  (effects/%@/effect.json)", index + 1, name as NSString, name))
        }
        print("")
        print("Built-in Base Shaders (\(baseShaders.count)):")
        for name in baseShaders {
            print("  - shaders/\(name).vert / .frag")
        }
    }

    // MARK: - compile-shader

    private struct CompileShaderOutput: Encodable {
        struct UniformSummary: Encodable {
            let name: String
            let type: String
            let offset: Int
            let size: Int
            let arrayCount: Int?
            let defaultValue: String?
        }

        struct ComboSummary: Encodable {
            let name: String
            let type: String
            let defaultValue: Int
            let activeValue: Int
        }

        let vertexInput: String
        let fragmentInput: String
        let metalDevice: String
        let cacheKey: String
        let transpileMs: Double
        let metalCompileMs: Double
        let materialBufferSize: Int
        let usesBones: Bool
        let textureSlots: [Int]
        let globalUniforms: [String]
        let combos: [ComboSummary]
        let materialUniforms: [UniformSummary]
        let vertexMSL: String?
        let fragmentMSL: String?
    }

    static func runCompileShader(args: [String]) async throws {
        let opts = try CLIParser.parse(args, valueFlags: ["vfs", "combo"])
        if opts.help {
            print("""
            Usage: kabe-cli compile-shader <vert> <frag> [--vfs <dir-or-pkg>] [--combo KEY=VAL ...] [--dump-msl] [--json]

            Compiles Wallpaper Engine GLSL-dialect vertex and fragment shaders to Metal (MSL)
            and validates compilation against the local Metal GPU driver.

            Options:
              --vfs <path>       Mount a directory or .pkg/.mpkg archive (repeatable; BuiltinAssetsProvider is always mounted last)
              --combo KEY=VAL    Override a shader combo value (repeatable)
              --dump-msl         Print generated vertex and fragment Metal Shading Language source
              --json             Output structured JSON
            """)
            return
        }
        guard opts.positionals.count >= 2 else {
            throw CLIError.invalidArguments("Expected <vert> <frag>. Usage: kabe-cli compile-shader <vert> <frag> [options]")
        }
        let vertArg = opts.positionals[0]
        let fragArg = opts.positionals[1]

        var combos: [String: Int] = [:]
        for rawCombo in opts.all("combo") {
            let parts = rawCombo.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let val = Int(parts[1]) else {
                throw CLIError.invalidArguments("Invalid --combo '\(rawCombo)'. Expected KEY=INT")
            }
            combos[parts[0]] = val
        }

        var mounts: [any VFSMount] = []
        for vfsPath in opts.all("vfs") {
            let url = URL(fileURLWithPath: vfsPath).standardizedFileURL
            var isDir = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir) else {
                throw KabeError.fileNotFound(url.path(percentEncoded: false))
            }
            if isDir.boolValue {
                mounts.append(try DirectoryVFSMount(rootURL: url))
            } else {
                mounts.append(try PackageArchive(contentsOf: url))
            }
        }
        mounts.append(BuiltinAssetsProvider())
        let vfs = CompositeVFS(mounts: mounts)

        let vertSource = try loadShaderSource(argument: vertArg, vfs: vfs)
        let fragSource = try loadShaderSource(argument: fragArg, vfs: vfs)

        let transpileStart = CFAbsoluteTimeGetCurrent()
        let transpiler = ShaderTranspiler(vfs: vfs)
        let transpiled: TranspiledShaderProgram
        if vertSource.fromVFS && fragSource.fromVFS {
            transpiled = try transpiler.transpile(vertexPath: vertSource.vfsPath, fragmentPath: fragSource.vfsPath, combos: combos)
        } else {
            transpiled = try transpiler.transpile(vertexSource: vertSource.source, fragmentSource: fragSource.source, combos: combos)
        }
        let transpileMs = (CFAbsoluteTimeGetCurrent() - transpileStart) * 1000.0

        guard let device = MTLCreateSystemDefaultDevice() else {
            throw KabeError.metalUnavailable
        }
        let compileStart = CFAbsoluteTimeGetCurrent()
        let compiler = ShaderCompiler(device: device, cacheDirectory: nil, persistLibraries: false)
        let compiled = try await compiler.compile(transpiled)
        _ = try await compiler.makeRenderPipeline(for: compiled)
        let compileMs = (CFAbsoluteTimeGetCurrent() - compileStart) * 1000.0

        let reflection = compiled.reflection
        let uniformSummaries = reflection.materialUniforms.map { field in
            CompileShaderOutput.UniformSummary(
                name: field.name,
                type: field.type.rawValue,
                offset: field.offset,
                size: field.size,
                arrayCount: field.arrayCount,
                defaultValue: field.defaultValue.map(formatShaderValue)
            )
        }
        let comboSummaries = reflection.combos.values.sorted { $0.name < $1.name }.map { combo in
            CompileShaderOutput.ComboSummary(
                name: combo.name,
                type: combo.type,
                defaultValue: combo.defaultValue,
                activeValue: combo.value
            )
        }

        if opts.json {
            try emitJSON(CompileShaderOutput(
                vertexInput: vertArg,
                fragmentInput: fragArg,
                metalDevice: device.name,
                cacheKey: compiled.cacheKey,
                transpileMs: transpileMs,
                metalCompileMs: compileMs,
                materialBufferSize: reflection.materialBufferSize,
                usesBones: reflection.usesBones,
                textureSlots: reflection.textureSlots,
                globalUniforms: reflection.globalUniforms.sorted(),
                combos: comboSummaries,
                materialUniforms: uniformSummaries,
                vertexMSL: opts.dumpMSL ? transpiled.vertexMSL : nil,
                fragmentMSL: opts.dumpMSL ? transpiled.fragmentMSL : nil
            ))
            return
        }

        print("Metal Shader Compilation Succeeded")
        print("  Device:           \(device.name)")
        print("  Vertex:           \(vertArg)")
        print("  Fragment:         \(fragArg)")
        print("  Transpile Time:   \(String(format: "%.2f ms", transpileMs))")
        print("  Metal PSO Time:   \(String(format: "%.2f ms", compileMs))")
        print("  Cache Key:        \(compiled.cacheKey.prefix(16))...")
        print("  Material Buffer:  \(reflection.materialBufferSize) bytes")
        print("  Texture Slots:    \(reflection.textureSlots.isEmpty ? "none" : reflection.textureSlots.map { "g_Texture\($0)" }.joined(separator: ", "))")
        print("  Uses Bones:       \(reflection.usesBones ? "yes" : "no")")

        if !comboSummaries.isEmpty {
            print("")
            print("Combos (\(comboSummaries.count)):")
            for c in comboSummaries {
                print("  - \(c.name) = \(c.activeValue) (default: \(c.defaultValue), type: \(c.type))")
            }
        }

        if !uniformSummaries.isEmpty {
            print("")
            print("Material Uniforms (\(uniformSummaries.count)):")
            print("  \(padRight("NAME", to: 22)) \(padRight("TYPE", to: 10)) \(padRight("OFFSET", to: 8)) \(padRight("SIZE", to: 8)) DEFAULT")
            print("  " + String(repeating: "-", count: 68))
            for u in uniformSummaries {
                let typeLabel = u.arrayCount.map { "\(u.type)[\($0)]" } ?? u.type
                print("  \(padRight(u.name, to: 22)) \(padRight(typeLabel, to: 10)) \(padRight(String(u.offset), to: 8)) \(padRight(String(u.size), to: 8)) \(u.defaultValue ?? "—")")
            }
        }

        if !reflection.globalUniforms.isEmpty {
            print("")
            print("Globals Referenced: \(reflection.globalUniforms.sorted().joined(separator: ", "))")
        }

        if opts.dumpMSL {
            print("")
            print("=== VERTEX MSL ===")
            print(transpiled.vertexMSL)
            print("=== FRAGMENT MSL ===")
            print(transpiled.fragmentMSL)
        }
    }

    private static func loadShaderSource(argument: String, vfs: CompositeVFS) throws -> (source: String, vfsPath: String, fromVFS: Bool) {
        if vfs.exists(argument) {
            return (try vfs.readString(argument), argument, true)
        }
        let prefixed = argument.hasPrefix("shaders/") ? argument : "shaders/\(argument)"
        if vfs.exists(prefixed) {
            return (try vfs.readString(prefixed), prefixed, true)
        }
        let diskURL = URL(fileURLWithPath: argument).standardizedFileURL
        if FileManager.default.fileExists(atPath: diskURL.path(percentEncoded: false)) {
            let text = try String(contentsOf: diskURL, encoding: .utf8)
            return (text, argument, false)
        }
        throw KabeError.fileNotFound(argument)
    }

    private static func formatShaderValue(_ value: ShaderValue) -> String {
        switch value {
        case .number(let n): return String(format: "%g", n)
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return s
        case .array(let arr): return "[\(arr.map(formatShaderValue).joined(separator: ", "))]"
        case .object: return "{...}"
        case .null: return "null"
        }
    }

    // MARK: - eval-script

    private struct EvalScriptOutput: Encodable {
        struct FrameResult: Encodable {
            let frame: Int
            let runtimeSeconds: Double
            let value: String
        }

        struct LogEntry: Encodable {
            let level: String
            let message: String
            let timestamp: Double
        }

        let file: String
        let framesExecuted: Int
        let deltaTime: Double
        let initValue: String?
        let frames: [FrameResult]
        let logs: [LogEntry]
    }

    static func runEvalScript(args: [String]) throws {
        let opts = try CLIParser.parse(args, valueFlags: ["frames", "dt"])
        if opts.help {
            print("""
            Usage: kabe-cli eval-script <js-file> [--frames N] [--dt SECONDS] [--json]

            Runs a Wallpaper Engine SceneScript file in JavaScriptCore, invoking init() and
            stepping update() for N frames while printing return values and console logs.
            """)
            return
        }
        guard let jsPath = opts.positionals.first else {
            throw CLIError.invalidArguments("Missing <js-file>. Usage: kabe-cli eval-script <js-file> [--frames N]")
        }
        let frames = max(0, try opts.intValue("frames") ?? 5)
        let dt = max(0.0001, try opts.doubleValue("dt") ?? (1.0 / 60.0))

        let fileURL = URL(fileURLWithPath: jsPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
            throw KabeError.fileNotFound(fileURL.path(percentEncoded: false))
        }
        let source = try String(contentsOf: fileURL, encoding: .utf8)

        let engine = SceneScriptEngine()
        let instance = engine.loadScript(source, id: fileURL.lastPathComponent)
        if let err = instance.lastError {
            throw KabeError.scriptExecutionFailed(err)
        }

        var current: ScriptValue = .number(0)
        var initFormatted: String?
        if instance.hasInit {
            current = instance.evaluateInit(current)
            if let err = instance.lastError {
                throw KabeError.scriptExecutionFailed(err)
            }
            initFormatted = formatScriptValue(current)
        }

        var frameResults: [EvalScriptOutput.FrameResult] = []
        for frame in 1...max(1, frames) {
            guard frames > 0 else { break }
            engine.tick(deltaTime: dt)
            if instance.hasUpdate {
                current = instance.evaluateUpdate(current)
                if let err = instance.lastError {
                    throw KabeError.scriptExecutionFailed(err)
                }
            }
            frameResults.append(.init(
                frame: frame,
                runtimeSeconds: engine.runtime,
                value: formatScriptValue(current)
            ))
        }

        let logEntries = engine.logs.map { entry in
            EvalScriptOutput.LogEntry(level: entry.level.rawValue, message: entry.message, timestamp: entry.timestamp)
        }

        if opts.json {
            try emitJSON(EvalScriptOutput(
                file: fileURL.path(percentEncoded: false),
                framesExecuted: frameResults.count,
                deltaTime: dt,
                initValue: initFormatted,
                frames: frameResults,
                logs: logEntries
            ))
            return
        }

        print("SceneScript Evaluation: \(fileURL.lastPathComponent)")
        if let initFormatted {
            print("  init()   -> \(initFormatted)")
        }
        for frame in frameResults {
            print(String(format: "  frame %2d (t=%.4fs) -> %@", frame.frame, frame.runtimeSeconds, frame.value as NSString))
        }
        if !logEntries.isEmpty {
            print("")
            print("Logs (\(logEntries.count)):")
            for log in logEntries {
                print("  [\(log.level.uppercased())] \(log.message)")
            }
        }
    }

    private static func formatScriptValue(_ value: ScriptValue) -> String {
        switch value {
        case .number(let n): return String(format: "%g", n)
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return "\"\(s)\""
        case .vec2(let x, let y): return String(format: "Vec2(%g, %g)", x, y)
        case .vec3(let x, let y, let z): return String(format: "Vec3(%g, %g, %g)", x, y, z)
        case .vec4(let x, let y, let z, let w): return String(format: "Vec4(%g, %g, %g, %g)", x, y, z, w)
        case .null: return "null"
        case .array(let arr): return "[\(arr.map(formatScriptValue).joined(separator: ", "))]"
        case .object(let dict):
            let pairs = dict.keys.sorted().map { "\($0): \(formatScriptValue(dict[$0] ?? .null))" }
            return "{\(pairs.joined(separator: ", "))}"
        }
    }
}
