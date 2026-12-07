import Foundation
import KabeAssets
import KabeCore

enum InspectCommand {
    static func run(args: [String]) throws {
        let opts = try CLIParser.parse(args)
        if opts.help {
            print("""
            Usage: kabe-cli inspect <path> [--json]

            Automatically detects and inspects:
              - Wallpaper directory or project.json
              - Package archive (.pkg / .mpkg)
              - Texture file (.tex)
              - Model / Puppet Warp file (.mdl)
            """)
            return
        }
        guard let targetPath = opts.positionals.first else {
            throw CLIError.invalidArguments("Missing <path>. Usage: kabe-cli inspect <path> [--json]")
        }
        let url = URL(fileURLWithPath: targetPath).standardizedFileURL
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory) else {
            throw KabeError.fileNotFound(url.path(percentEncoded: false))
        }

        if isDirectory.boolValue || url.lastPathComponent.lowercased() == "project.json" {
            let dirURL = isDirectory.boolValue ? url : url.deletingLastPathComponent()
            try inspectProject(directoryURL: dirURL, json: opts.json)
            return
        }

        switch url.pathExtension.lowercased() {
        case "pkg", "mpkg":
            try inspectPackage(url: url, json: opts.json)
        case "tex":
            try inspectTex(url: url, json: opts.json)
        case "mdl":
            try inspectMdl(url: url, json: opts.json)
        case "json":
            try inspectProject(directoryURL: url.deletingLastPathComponent(), json: opts.json)
        default:
            throw CLIError.invalidArguments("Unsupported file type '.\(url.pathExtension)' at \(url.path(percentEncoded: false))")
        }
    }

    // MARK: - Project Inspection

    private struct ProjectReport: Encodable {
        struct PropertyEntry: Encodable {
            let key: String
            let type: String
            let label: String
            let defaultValue: String
            let condition: String?
            let order: Int
            let optionCount: Int
        }

        let kind = "project"
        let id: String
        let title: String
        let type: String
        let author: String?
        let file: String
        let preview: String?
        let tags: [String]
        let supportsAudioProcessing: Bool
        let supportsVideo: Bool
        let sizeBytes: UInt64
        let packages: [String]
        let properties: [PropertyEntry]
    }

    private static func inspectProject(directoryURL: URL, json: Bool) throws {
        let item = try WorkshopScanner(workshopRoots: []).scanItem(at: directoryURL)
        let propSet = UserPropertySet(project: item.project)
        let children = (try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path(percentEncoded: false))) ?? []
        let packages = children.filter {
            let ext = URL(fileURLWithPath: $0).pathExtension.lowercased()
            return ext == "pkg" || ext == "mpkg"
        }.sorted()

        let entries: [ProjectReport.PropertyEntry] = propSet.orderedKeys.compactMap { key in
            guard let def = propSet.definitions[key] else { return nil }
            return ProjectReport.PropertyEntry(
                key: key,
                type: def.type.rawValue,
                label: propSet.localizedText(for: key) ?? def.text ?? key,
                defaultValue: formatPropertyValue(def.value),
                condition: def.condition,
                order: def.order,
                optionCount: def.options.count
            )
        }

        if json {
            try emitJSON(ProjectReport(
                id: item.id,
                title: item.project.title,
                type: item.project.type.rawValue,
                author: item.project.author,
                file: item.project.file,
                preview: item.previewURL?.lastPathComponent ?? item.project.preview,
                tags: item.project.tags,
                supportsAudioProcessing: item.project.general.supportsAudioProcessing,
                supportsVideo: item.project.general.supportsVideo,
                sizeBytes: item.sizeBytes,
                packages: packages,
                properties: entries
            ))
            return
        }

        print("Wallpaper Project")
        print("  Title:     \(item.project.title.isEmpty ? "(untitled)" : item.project.title)")
        print("  ID:        \(item.id)")
        print("  Type:      \(item.project.type.rawValue)")
        if let author = item.project.author, !author.isEmpty {
            print("  Author:    \(author)")
        }
        print("  Entry:     \(item.project.file)")
        print("  Preview:   \(item.previewURL?.lastPathComponent ?? item.project.preview ?? "none")")
        print("  Size:      \(formatByteSize(item.sizeBytes)) (\(item.sizeBytes) bytes)")
        print("  Audio:     \(item.project.general.supportsAudioProcessing ? "yes" : "no")")
        if !item.project.tags.isEmpty {
            print("  Tags:      \(item.project.tags.joined(separator: ", "))")
        }
        if !packages.isEmpty {
            print("  Packages:  \(packages.joined(separator: ", "))")
        }

        print("")
        print("User Properties (\(entries.count))")
        if entries.isEmpty {
            print("  (none)")
        } else {
            print("  \(padRight("KEY", to: 24)) \(padRight("TYPE", to: 12)) \(padRight("DEFAULT", to: 22)) LABEL")
            print("  " + String(repeating: "-", count: 78))
            for entry in entries {
                let cond = entry.condition.map { " [if: \($0)]" } ?? ""
                print("  \(padRight(entry.key, to: 24)) \(padRight(entry.type, to: 12)) \(padRight(entry.defaultValue, to: 22)) \(entry.label)\(cond)")
            }
        }
    }

    // MARK: - Package Inspection

    private struct PackageReport: Encodable {
        struct Entry: Encodable {
            let path: String
            let offset: UInt32
            let length: UInt32
        }

        let kind = "package"
        let path: String
        let version: String
        let entryCount: Int
        let totalPayloadBytes: UInt64
        let entries: [Entry]
    }

    private static func inspectPackage(url: URL, json: Bool) throws {
        let archive = try PackageArchive(contentsOf: url)
        let totalPayload = archive.entries.reduce(UInt64(0)) { $0 + UInt64($1.length) }

        if json {
            try emitJSON(PackageReport(
                path: url.path(percentEncoded: false),
                version: archive.version,
                entryCount: archive.entries.count,
                totalPayloadBytes: totalPayload,
                entries: archive.entries.map { .init(path: $0.path, offset: $0.offset, length: $0.length) }
            ))
            return
        }

        print("Package Archive (\(archive.version))")
        print("  File:          \(url.lastPathComponent)")
        print("  Entries:       \(archive.entries.count)")
        print("  Payload Size:  \(formatByteSize(totalPayload)) (\(totalPayload) bytes)")
        print("")
        print("  \(padRight("OFFSET", to: 12)) \(padRight("LENGTH", to: 12)) PATH")
        print("  " + String(repeating: "-", count: 72))
        for entry in archive.entries {
            print("  \(padRight(String(entry.offset), to: 12)) \(padRight(String(entry.length), to: 12)) \(entry.path)")
        }
    }

    // MARK: - TEX Inspection

    private struct TexReport: Encodable {
        struct MipSummary: Encodable {
            let level: Int
            let width: Int
            let height: Int
            let byteCount: Int
        }

        let kind = "tex"
        let path: String
        let texVersion: Int
        let containerVersion: Int
        let gpuFormat: String
        let sourceFormat: Int32
        let freeImageFormat: Int32
        let textureWidth: Int
        let textureHeight: Int
        let imageWidth: Int
        let imageHeight: Int
        let flags: [String]
        let imageCount: Int
        let mipmapLevels: [MipSummary]
        let embeddedVideoBytes: Int?
        let spriteFrameCount: Int?
        let spriteDurationSeconds: Double?
    }

    private static func inspectTex(url: URL, json: Bool) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let tex = try TexParser.parse(data)

        var flagNames: [String] = []
        if tex.flags.contains(.noInterpolation) { flagNames.append("noInterpolation") }
        if tex.flags.contains(.clampUVs) { flagNames.append("clampUVs") }
        if tex.flags.contains(.animated) { flagNames.append("animated") }
        if tex.flags.contains(.placeholder) { flagNames.append("placeholder") }
        if tex.flags.contains(.video) { flagNames.append("video") }

        let firstImageMips: [TexReport.MipSummary] = (tex.images.first ?? []).enumerated().map { idx, mip in
            .init(level: idx, width: mip.width, height: mip.height, byteCount: mip.data.count)
        }

        if json {
            try emitJSON(TexReport(
                path: url.path(percentEncoded: false),
                texVersion: tex.version,
                containerVersion: tex.containerVersion,
                gpuFormat: String(describing: tex.format),
                sourceFormat: tex.sourceFormat,
                freeImageFormat: tex.freeImageFormat,
                textureWidth: tex.textureWidth,
                textureHeight: tex.textureHeight,
                imageWidth: tex.imageWidth,
                imageHeight: tex.imageHeight,
                flags: flagNames,
                imageCount: tex.images.count,
                mipmapLevels: firstImageMips,
                embeddedVideoBytes: tex.embeddedVideoData?.count,
                spriteFrameCount: tex.animation?.frames.count,
                spriteDurationSeconds: tex.animation?.duration
            ))
            return
        }

        print("TEX Texture (TEXV000\(tex.version) / TEXB000\(tex.containerVersion))")
        print("  File:             \(url.lastPathComponent)")
        print("  GPU Format:       \(tex.format) (source=\(tex.sourceFormat), freeImage=\(tex.freeImageFormat))")
        print("  Texture Size:     \(tex.textureWidth) x \(tex.textureHeight)")
        print("  Image Size:       \(tex.imageWidth) x \(tex.imageHeight)")
        print("  Flags:            \(flagNames.isEmpty ? "none" : flagNames.joined(separator: ", "))")
        print("  Images / Mips:    \(tex.images.count) image(s), \(firstImageMips.count) mip level(s) on image 0")
        for mip in firstImageMips {
            print("    - Mip \(mip.level): \(mip.width)x\(mip.height) (\(formatByteSize(UInt64(mip.byteCount))))")
        }
        if let videoData = tex.embeddedVideoData {
            print("  Embedded Video:   \(formatByteSize(UInt64(videoData.count))) (\(videoData.count) bytes)")
        }
        if let anim = tex.animation {
            print("  Sprite Animation: v\(anim.version), \(anim.frames.count) frames, \(String(format: "%.3fs", anim.duration)), \(anim.gifWidth)x\(anim.gifHeight)")
        }
    }

    // MARK: - MDL Inspection

    private struct MdlReport: Encodable {
        struct MeshSummary: Encodable {
            let index: Int
            let vertices: Int
            let triangles: Int
            let vertexFormatHex: String
            let wideIndices: Bool
            let materialPaths: [String]
        }

        struct AnimationSummary: Encodable {
            let id: Int32
            let name: String
            let mode: String
            let fps: Float
            let frameCount: Int
            let trackCount: Int
        }

        let kind = "mdl"
        let path: String
        let version: Int
        let meshes: [MeshSummary]
        let boneCount: Int
        let boneNames: [String]
        let animations: [AnimationSummary]
    }

    private static func inspectMdl(url: URL, json: Bool) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let mdl = try MdlParser.parse(data)

        let meshSummaries = mdl.meshes.enumerated().map { idx, mesh in
            MdlReport.MeshSummary(
                index: idx,
                vertices: mesh.vertices.count,
                triangles: mesh.indices.count / 3,
                vertexFormatHex: String(format: "0x%08X", mesh.vertexFormat),
                wideIndices: mesh.usesWideIndices,
                materialPaths: mesh.materialPaths
            )
        }

        let boneNames = mdl.skeleton?.bones.map(\.name) ?? []
        let animSummaries = mdl.animations.map { anim in
            MdlReport.AnimationSummary(
                id: anim.id,
                name: anim.name,
                mode: anim.mode.rawValue,
                fps: anim.fps,
                frameCount: anim.frameCount,
                trackCount: anim.tracks.count
            )
        }

        if json {
            try emitJSON(MdlReport(
                path: url.path(percentEncoded: false),
                version: mdl.version,
                meshes: meshSummaries,
                boneCount: boneNames.count,
                boneNames: boneNames,
                animations: animSummaries
            ))
            return
        }

        print("MDL Model (MDLV\(String(format: "%04d", mdl.version)))")
        print("  File:        \(url.lastPathComponent)")
        print("  Meshes:      \(meshSummaries.count)")
        for m in meshSummaries {
            print("    - Mesh \(m.index): \(m.vertices) vertices, \(m.triangles) triangles, format=\(m.vertexFormatHex), wideIndices=\(m.wideIndices)")
            if !m.materialPaths.isEmpty {
                print("      Materials: \(m.materialPaths.joined(separator: ", "))")
            }
        }
        print("  Skeleton:    \(boneNames.count) bone(s)")
        if let skeleton = mdl.skeleton {
            for (i, bone) in skeleton.bones.enumerated() {
                let parentText = bone.parentIndex.map { "parent=\($0)" } ?? "root"
                print("    - [\(i)] \(bone.name) (\(parentText), type=\(bone.type))")
            }
        }
        print("  Animations:  \(animSummaries.count) clip(s)")
        for a in animSummaries {
            let duration = Double(a.frameCount) / Double(a.fps)
            print("    - [\(a.id)] \(a.name) (\(a.mode), \(a.fps) fps, \(a.frameCount) frames, \(String(format: "%.2fs", duration)), \(a.trackCount) tracks)")
        }
    }

    private static func formatPropertyValue(_ value: UserPropertyValue?) -> String {
        switch value {
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return String(format: "%g", n)
        case .color(let r, let g, let b): return String(format: "%.2f %.2f %.2f", r, g, b)
        case .string(let s): return "\"\(s)\""
        case nil: return "—"
        }
    }
}
