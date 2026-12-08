import Foundation
import KabeCore
import KabeScript
import KabeShader

/// A lossless JSON field map. Pass constants and extension fields retain their authored names.
public typealias SceneFields = [String: ShaderValue]

public protocol SceneValueDecodable: Sendable {
    static func decodeSceneValue(_ raw: ShaderValue) -> Self?
}

/// WPE uses the same envelope in general settings, layer properties and nested pass values.
public struct SceneBoundValue<T: SceneValueDecodable>: Decodable, Sendable {
    public let value: T
    public let user: String?
    /// Optional equality condition of an object user binding (`{"name": ..., "condition": ...}`).
    /// Wallpaper Engine uses this to project combo/string user properties onto boolean values.
    public let userCondition: ShaderValue?
    public let script: String?
    public let scriptProperties: SceneFields

    public init(from decoder: Decoder) throws {
        try self.init(raw: ShaderValue(from: decoder))
    }

    public init(raw: ShaderValue) throws {
        let envelope = raw.envelope
        guard let value = T.decodeSceneValue(envelope?["value"] ?? raw) else {
            throw KabeError.invalidFormat("Expected scene property of type \(T.self)")
        }
        self.value = value
        if let userValue = envelope?["user"] {
            if let direct = userValue.text {
                user = direct
                userCondition = nil
            } else if case .object(let binding) = userValue.base {
                user = binding["name"]?.text
                userCondition = binding["condition"]
            } else {
                user = nil
                userCondition = nil
            }
        } else {
            user = nil
            userCondition = nil
        }
        script = envelope?["script"]?.text
        scriptProperties = envelope?["scriptproperties"]?.fields ?? [:]
    }
}

extension ShaderValue: SceneValueDecodable {
    public static func decodeSceneValue(_ raw: ShaderValue) -> ShaderValue? { raw }
    var envelope: SceneFields? {
        guard case .object(let map) = self else { return nil }
        if map["value"] != nil { return map }
        if case .object(let anim) = map["animation"],
           anim["c0"] != nil || anim["c1"] != nil || anim["c2"] != nil || anim["c3"] != nil || anim["options"] != nil {
            return map
        }
        return nil
    }
    var base: ShaderValue { envelope?["value"] ?? self }
    var fields: SceneFields { if case .object(let map) = base { map } else { [:] } }
    var list: [ShaderValue] { if case .array(let values) = base { values } else { [] } }
    var text: String? { if case .string(let s) = base { s } else { nil } }
    var numbers: [Double] {
        switch base {
        case .number(let n): return n.isFinite ? [n] : []
        case .bool(let b): return [b ? 1 : 0]
        case .string(let s):
            // Fast ASCII UTF-8 numeric scan without Unicode Character.isWhitespace lookups.
            var result: [Double] = []
            s.utf8.withContiguousStorageIfAvailable { buf in
                let count = buf.count
                var i = 0
                while i < count {
                    while i < count {
                        let b = buf[i]
                        if b == 32 || b == 9 || b == 10 || b == 13 || b == 44 { i += 1 } else { break }
                    }
                    let start = i
                    while i < count {
                        let b = buf[i]
                        if b == 32 || b == 9 || b == 10 || b == 13 || b == 44 { break }
                        i += 1
                    }
                    if i > start, let token = String(bytes: buf[start..<i], encoding: .utf8),
                       let v = Double(token), v.isFinite {
                        result.append(v)
                    }
                }
            } ?? {
                result = s.split { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "," }
                    .compactMap { Double($0) }.filter(\.isFinite)
            }()
            return result
        case .array(let a): return a.flatMap(\.numbers)
        default: return []
        }
    }
    var scriptValue: ScriptValue {
        switch base {
        case .string(let s): .string(s)
        case .number(let n): .number(n)
        case .bool(let b): .bool(b)
        case .array(let a): .array(a.map(\.scriptValue))
        case .object(let o): .object(o.mapValues(\.scriptValue))
        case .null: .null
        }
    }
    var scriptVectorOrValue: ScriptValue {
        let n = numbers
        if let text, text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).count != n.count { return .string(text) }
        switch n.count {
        case 2: return .vec2(n[0], n[1])
        case 3: return .vec3(n[0], n[1], n[2])
        case 4: return .vec4(n[0], n[1], n[2], n[3])
        default: return scriptValue
        }
    }
    init(_ value: ScriptValue) {
        switch value {
        case .number(let n): self = n.isFinite ? .number(n) : .null
        case .string(let s): self = .string(s)
        case .bool(let b): self = .bool(b)
        case .vec2(let x, let y): self = .array([x, y].map(Self.number))
        case .vec3(let x, let y, let z): self = .array([x, y, z].map(Self.number))
        case .vec4(let x, let y, let z, let w): self = .array([x, y, z, w].map(Self.number))
        case .object(let o): self = .object(o.mapValues(Self.init))
        case .array(let a): self = .array(a.map(Self.init))
        case .null: self = .null
        }
    }
}
extension Double: SceneValueDecodable {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Double? { raw.numbers.first }
}
extension Float: SceneValueDecodable {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Float? {
        guard let n = raw.numbers.first.map(Float.init), n.isFinite else { return nil }
        return n
    }
}
extension Int: SceneValueDecodable {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Int? { raw.numbers.first.flatMap(Int.init(exactly:)) }
}
extension Bool: SceneValueDecodable {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Bool? {
        raw.text.flatMap { Bool($0.lowercased()) } ?? raw.numbers.first.map { $0 != 0 }
    }
}
extension String: SceneValueDecodable {
    public static func decodeSceneValue(_ raw: ShaderValue) -> String? { raw.text }
}
extension SIMD2: SceneValueDecodable where Scalar == Float {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Self? {
        let a = raw.numbers
        return a.first.map { Self(Float($0), Float(a.count > 1 ? a[1] : $0)) }
    }
}
extension SIMD3: SceneValueDecodable where Scalar == Float {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Self? {
        let a = raw.numbers
        return a.first.map {
            Self(Float($0), Float(a.count > 1 ? a[1] : $0), Float(a.count > 2 ? a[2] : a.count == 1 ? $0 : 0))
        }
    }
}
extension SIMD4: SceneValueDecodable where Scalar == Float {
    public static func decodeSceneValue(_ raw: ShaderValue) -> Self? {
        let a = raw.numbers
        guard let v = SIMD3<Float>.decodeSceneValue(raw) else { return nil }
        return Self(v, Float(a.count > 3 ? a[3] : 1))
    }
}

extension Dictionary where Key == String, Value == ShaderValue {
    public func bound<T: SceneValueDecodable>(_ key: String, as: T.Type) throws -> SceneBoundValue<T>? {
        try self[key].map { try .init(raw: $0) }
    }
    func get<T: SceneValueDecodable>(_ key: String, _ fallback: T) -> T {
        self[key].flatMap(T.decodeSceneValue) ?? fallback
    }
    func entries(_ key: String) -> [SceneFields] {
        guard let v = self[key] else { return [] }
        if case .object = v.base { return [v.fields] }
        return v.list.map(\.fields)
    }
}

public enum SceneObjectKind: String, Sendable, CaseIterable {
    case composition, fullscreen, particle, text, light, sound, image, model, group
}

public struct SceneObject: Sendable {
    public let id: Int
    public let kind: SceneObjectKind
    public let fields: SceneFields
    public var name: String { fields.get("name", "\(kind.rawValue) \(id)") }
    public var effects: [SceneFields] { fields.entries("effects") }
    public var animationLayers: [SceneFields] { fields.entries("animationlayers") }
}

public struct SceneDocument: Decodable, Sendable {
    public let general: SceneFields
    public let camera: SceneFields
    public let objects: [SceneObject]

    private enum CodingKeys: String, CodingKey { case general, camera, objects }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        general = try c.decodeIfPresent(SceneFields.self, forKey: .general) ?? [:]
        camera = try c.decodeIfPresent(SceneFields.self, forKey: .camera) ?? [:]
        let raw = try c.decode([SceneFields].self, forKey: .objects)
        var ids = Set<Int>()
        var result: [SceneObject] = []
        func append(_ fields: SceneFields, parent: Int?) throws {
            var fields = fields
            let id = fields.get("id", result.count + 1)
            guard ids.insert(id).inserted else { throw KabeError.invalidFormat("Duplicate scene object id \(id)") }
            let kind = Self.resolveKind(for: fields)
            if let parent, fields["parent"] == nil { fields["parent"] = .number(Double(parent)) }
            result.append(SceneObject(id: id, kind: kind, fields: fields))
            if kind == .composition {
                let nested = fields["composition"]?.fields["objects"]?.list ?? fields["children"]?.list ?? []
                for child in nested where !child.fields.isEmpty { try append(child.fields, parent: id) }
            }
        }
        for fields in raw { try append(fields, parent: nil) }
        objects = result
    }

    public static func resolveKind(for fields: SceneFields) -> SceneObjectKind {
        if let explicit = SceneObjectKind(rawValue: fields.get("type", "")) {
            return explicit
        }
        if let img = fields["image"]?.text?.lowercased(), img.contains("fullscreenlayer") {
            return .fullscreen
        }
        if let matched = SceneObjectKind.allCases.first(where: {
            guard let value = fields[$0.rawValue] else { return false }
            return value.base != .bool(false)
        }) {
            return matched
        }
        // Wallpaper Engine uses empty group/folder nodes for parent transform & visibility propagation.
        return .group
    }

    public init(data: Data) throws { self = try JSONDecoder().decode(Self.self, from: VFSPath.stripUTF8BOM(data)) }
    public init(vfs: any VirtualFileSystem, path: String = "scene.json") throws {
        let root = try Self(data: vfs.readData(path))
        general = root.general; camera = root.camera
        var expanded: [SceneObject] = [], used = Set(root.objects.map(\.id)), nextID = 1
        func append(_ layer: SceneObject, file: String, stack: Set<String>) throws {
            expanded.append(layer)
            guard layer.kind == .composition,
                let name = layer.fields["composition"]?.text ?? layer.fields["composition"]?.fields["file"]?.text,
                name.lowercased().hasSuffix(".json")
            else { return }
            let folder = (file as NSString).deletingLastPathComponent as NSString
            let childPath = vfs.exists(name)
                ? name
                : (vfs.resolveWorkshopAsset(name) ?? folder.appendingPathComponent(name))
            let key = VFSPath.normalize(childPath).lowercased()
            guard stack.count < 64, !stack.contains(key), expanded.count < 100_000 else {
                throw KabeError.invalidFormat("Recursive or oversized composition \(childPath)")
            }
            let subscene = try Self(data: vfs.readData(childPath))
            var ids: [Int: Int] = [:]
            for object in subscene.objects {
                var id = object.id
                if used.contains(id) {
                    while used.contains(nextID) { nextID += 1 }
                    id = nextID
                }
                used.insert(id); ids[object.id] = id
            }
            for object in subscene.objects {
                let id = ids[object.id]!
                var f = object.fields
                f["id"] = .number(Double(id))
                f["parent"] = .number(Double(f["parent"].flatMap(Int.decodeSceneValue).flatMap { ids[$0] } ?? layer.id))
                for key in ["children", "composition"] {
                    if case .array(let a) = f[key] {
                        f[key] = .array(
                            a.map { value in
                                Int.decodeSceneValue(value).flatMap { ids[$0] }.map { .number(Double($0)) } ?? value
                            })
                    }
                }
                try append(SceneObject(id: id, kind: object.kind, fields: f), file: childPath, stack: stack.union([key]))
            }
        }
        for layer in root.objects { try append(layer, file: path, stack: [VFSPath.normalize(path).lowercased()]) }
        objects = expanded
    }
}
