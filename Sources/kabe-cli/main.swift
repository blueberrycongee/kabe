import Darwin
import Foundation

enum KabeCLI {
    @MainActor static func run(arguments: [String]) async -> Int32 {
        guard let subcommand = arguments.first else {
            printUsage()
            return 0
        }

        let rest = Array(arguments.dropFirst())
        do {
            switch subcommand {
            case "--help", "-h", "help":
                printUsage()
            case "version", "--version", "-v":
                if rest.contains("--json") {
                    try emitJSON(["name": "kabe-cli", "version": kabeCLIVersion])
                } else {
                    print("kabe-cli \(kabeCLIVersion) (Native macOS Wallpaper Engine)")
                }
            case "scan":
                try RuntimeAndAudioCommands.runScan(args: rest)
            case "inspect":
                try InspectCommand.run(args: rest)
            case "unpack":
                try RuntimeAndAudioCommands.runUnpack(args: rest)
            case "compile-shader":
                try await ShaderAndScriptCommands.runCompileShader(args: rest)
            case "list-builtin-effects":
                try ShaderAndScriptCommands.runListBuiltinEffects(args: rest)
            case "eval-script":
                try ShaderAndScriptCommands.runEvalScript(args: rest)
            case "audio-check":
                try RuntimeAndAudioCommands.runAudioCheck(args: rest)
            case "render":
                try await RuntimeAndAudioCommands.runRender(args: rest)
            case "benchmark":
                try await RuntimeAndAudioCommands.runBenchmark(args: rest)
            case "audit":
                try await AuditCommand.run(args: rest)
            case "run":
                try RuntimeAndAudioCommands.runRun(args: rest)
            default:
                printStderr("Error: Unknown subcommand '\(subcommand)'")
                printStderr("Run 'kabe-cli --help' for usage.")
                return 2
            }
            return 0
        } catch let error as CLIError {
            printStderr("Error: \(error.localizedDescription)")
            return 2
        } catch {
            printStderr("Error: \(error.localizedDescription)")
            return 1
        }
    }

    static func printUsage() {
        print("""
        kabe-cli \(kabeCLIVersion) — Native macOS Wallpaper Engine Developer & Diagnostic CLI

        USAGE:
          kabe-cli <subcommand> [options]

        SUBCOMMANDS:
          scan [dir...]                     Scan Steam Workshop or custom directories for wallpapers
          inspect <path>                    Inspect a wallpaper folder, project.json, .pkg, .tex, or .mdl
          unpack <pkg-file> <output-dir>    Safely extract a .pkg / .mpkg package archive
          compile-shader <vert> <frag>      Transpile and compile WPE shaders to Metal on local GPU
          list-builtin-effects              List all 37 built-in MIT-licensed compatible effects
          eval-script <js-file>             Execute a SceneScript file in JavaScriptCore
          audio-check                       Self-test vDSP FFT spectrum analyzer & system audio status
          render <wallpaper-dir>            Render a scene to PNG with Metal
          benchmark <wallpaper-dir>         Measure Metal scene frame timings
          audit <dir-or-root>               Batch-audit wallpapers and write parity metrics + PNGs
          run <wallpaper-dir>               Run a wallpaper on the macOS desktop
          version                           Print CLI version

        GLOBAL OPTIONS:
          --json                            Emit machine-readable JSON output
          -h, --help                        Show help for kabe-cli or a subcommand
        """)
    }
}

let exitCode = await KabeCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
Darwin.exit(exitCode)
