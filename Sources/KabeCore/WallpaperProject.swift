import Foundation
import JavaScriptCore

public enum UserPropertyType: String, Codable, Sendable, Equatable {
    case slider
    case bool
    case color
    case combo
    case text
    case textinput
    case file
    case directory
    case scenetexture
    case texture
    case group
    case usershortcut
    case unknown

    public init(rawCaseInsensitive: String) {
        switch rawCaseInsensitive.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "slider": self = .slider
        case "bool", "boolean", "checkbox": self = .bool
        case "color", "colour": self = .color
        case "combo": self = .combo
        case "text": self = .text
        case "textinput", "text_input": self = .textinput
        case "file": self = .file
        case "directory", "dir": self = .directory
        case "scenetexture", "scene_texture": self = .scenetexture
        case "texture": self = .texture
        case "group": self = .group
        case "usershortcut", "user_shortcut": self = .usershortcut
        default: self = .unknown
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawCaseInsensitive: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct UserPropertyOption: Codable, Sendable, Equatable {
    public var label: String
    public var value: UserPropertyValue
    public var condition: String?

    public init(label: String, value: UserPropertyValue, condition: String? = nil) {
        self.label = label
        self.value = value
        self.condition = condition
    }

    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        guard let parsed = Self.parse(jsonValue: json) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid user property option")
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        try container.encode(label, forKey: DynamicCodingKey("label"))
        try encodePrimitiveUserPropertyValue(value, into: &container, forKey: DynamicCodingKey("value"))
        if let condition {
            try container.encode(condition, forKey: DynamicCodingKey("condition"))
        }
    }

    fileprivate static func parse(jsonValue: JSONValue) -> UserPropertyOption? {
        switch jsonValue {
        case .string(let string):
            return UserPropertyOption(label: string, value: .string(string))
        case .number(let number):
            return UserPropertyOption(
                label: UserPropertyValueCoercion.formatNumber(number),
                value: .number(number)
            )
        case .bool(let bool):
            return UserPropertyOption(label: bool ? "true" : "false", value: .bool(bool))
        case .object(let object):
            let label = lookupJSONValue(object, names: ["label", "text", "title"])?.asString
            let rawValue = lookupJSONValue(object, names: ["value"])
            let value = rawValue.flatMap { UserPropertyValueCoercion.primitive(jsonValue: $0) }
            let condition = lookupJSONValue(object, names: ["condition"])?.asString
            guard let label else { return nil }
            return UserPropertyOption(
                label: label,
                value: value ?? .string(label),
                condition: condition
            )
        case .null, .array:
            return nil
        }
    }
}

public struct UserProperty: Codable, Sendable, Equatable {
    public var key: String
    public var type: UserPropertyType
    public var text: String?
    public var value: UserPropertyValue?
    public var order: Int
    public var condition: String?
    public var minimum: Double?
    public var maximum: Double?
    public var precision: Int?
    public var step: Double?
    public var editable: Bool
    public var options: [UserPropertyOption]
    public var mode: String?
    public var filter: String?

    public var min: Double? { minimum }
    public var max: Double? { maximum }

    public init(
        key: String,
        type: UserPropertyType,
        text: String? = nil,
        value: UserPropertyValue? = nil,
        order: Int = 0,
        condition: String? = nil,
        minimum: Double? = nil,
        maximum: Double? = nil,
        precision: Int? = nil,
        step: Double? = nil,
        editable: Bool = true,
        options: [UserPropertyOption] = [],
        mode: String? = nil,
        filter: String? = nil
    ) {
        self.key = key
        self.type = type
        self.text = text
        self.value = value
        self.order = order
        self.condition = condition
        self.minimum = minimum
        self.maximum = maximum
        self.precision = precision
        self.step = step
        self.editable = editable
        self.options = options
        self.mode = mode
        self.filter = filter
    }

    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        guard let parsed = Self.parse(jsonValue: json) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid user property")
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        try container.encode(type.rawValue, forKey: DynamicCodingKey("type"))
        if let text {
            try container.encode(text, forKey: DynamicCodingKey("text"))
        }
        if let value {
            try encodePrimitiveUserPropertyValue(value, into: &container, forKey: DynamicCodingKey("value"))
        }
        try container.encode(order, forKey: DynamicCodingKey("order"))
        if let condition {
            try container.encode(condition, forKey: DynamicCodingKey("condition"))
        }
        if let minimum {
            try container.encode(minimum, forKey: DynamicCodingKey("min"))
        }
        if let maximum {
            try container.encode(maximum, forKey: DynamicCodingKey("max"))
        }
        if let precision {
            try container.encode(precision, forKey: DynamicCodingKey("precision"))
        }
        if let step {
            try container.encode(step, forKey: DynamicCodingKey("step"))
        }
        if !editable {
            try container.encode(editable, forKey: DynamicCodingKey("editable"))
        }
        if !options.isEmpty {
            try container.encode(options, forKey: DynamicCodingKey("options"))
        }
        if let mode {
            try container.encode(mode, forKey: DynamicCodingKey("mode"))
        }
        if let filter {
            try container.encode(filter, forKey: DynamicCodingKey("filter"))
        }
    }

    fileprivate static func parse(jsonValue: JSONValue, fallbackKey: String = "") -> UserProperty? {
        guard case .object(let object) = jsonValue else { return nil }
        let typeText = lookupJSONValue(object, names: ["type"])?.asString
        let type = typeText.map { UserPropertyType(rawCaseInsensitive: $0) } ?? .text
        let key = lookupJSONValue(object, names: ["key", "name", "id"])?.asString ?? fallbackKey
        let rawValue = lookupJSONValue(object, names: ["value", "default", "defaultvalue"])
        let value = rawValue.flatMap { UserPropertyValueCoercion.coerce(jsonValue: $0, type: type) }

        var options: [UserPropertyOption] = []
        if let optionsJSON = lookupJSONValue(object, names: ["options"]) {
            switch optionsJSON {
            case .array(let array):
                options = array.compactMap { UserPropertyOption.parse(jsonValue: $0) }
            case .object(let optionObject):
                options = optionObject.keys.sorted().compactMap { optionKey in
                    guard let label = optionObject[optionKey]?.asString else { return nil }
                    return UserPropertyOption(label: label, value: .string(optionKey))
                }
            default:
                options = []
            }
        }

        return UserProperty(
            key: key,
            type: type,
            text: lookupJSONValue(object, names: ["text", "label", "title"])?.asString,
            value: value,
            order: lookupJSONValue(object, names: ["order", "index"])?.asInt ?? 0,
            condition: lookupJSONValue(object, names: ["condition"])?.asString,
            minimum: lookupJSONValue(object, names: ["min", "minimum"])?.asDouble,
            maximum: lookupJSONValue(object, names: ["max", "maximum"])?.asDouble,
            precision: lookupJSONValue(object, names: ["precision", "fraction"])?.asInt,
            step: lookupJSONValue(object, names: ["step"])?.asDouble,
            editable: lookupJSONValue(object, names: ["editable"])?.asBool ?? true,
            options: options,
            mode: lookupJSONValue(object, names: ["mode"])?.asString,
            filter: lookupJSONValue(object, names: ["filter"])?.asString
        )
    }
}

public struct WallpaperGeneralSettings: Codable, Sendable, Equatable {
    public var supportsAudioProcessing: Bool
    public var supportsVideo: Bool
    public var properties: [String: UserProperty]
    public var localization: [String: [String: String]]

    public init(
        supportsAudioProcessing: Bool = false,
        supportsVideo: Bool = false,
        properties: [String: UserProperty] = [:],
        localization: [String: [String: String]] = [:]
    ) {
        self.supportsAudioProcessing = supportsAudioProcessing
        self.supportsVideo = supportsVideo
        self.properties = properties
        self.localization = localization
    }

    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        self.init(jsonValue: json)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        if supportsAudioProcessing {
            try container.encode(supportsAudioProcessing, forKey: DynamicCodingKey("supportsaudioprocessing"))
        }
        if supportsVideo {
            try container.encode(supportsVideo, forKey: DynamicCodingKey("supportsvideo"))
        }
        if !properties.isEmpty {
            try container.encode(properties, forKey: DynamicCodingKey("properties"))
        }
        if !localization.isEmpty {
            try container.encode(localization, forKey: DynamicCodingKey("localization"))
        }
    }

    public func localizedString(for key: String, locale: String? = nil) -> String? {
        guard !localization.isEmpty else { return nil }
        var candidates: [String] = []
        let effectiveLocale = locale ?? Locale.current.identifier
        let normalized = effectiveLocale.replacingOccurrences(of: "_", with: "-").lowercased()
        candidates.append(normalized)
        if let language = normalized.split(separator: "-").first {
            candidates.append(String(language))
        }
        candidates.append(contentsOf: ["en-us", "en", "default"])

        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            if let table = localizationTable(named: candidate), let value = localizedValue(in: table, for: key) {
                return value
            }
        }
        for language in localization.keys.sorted() {
            if let table = localization[language], let value = localizedValue(in: table, for: key) {
                return value
            }
        }
        return nil
    }

    fileprivate init(jsonValue: JSONValue) {
        guard case .object(let object) = jsonValue else {
            self.init()
            return
        }

        var parsedProperties: [String: UserProperty] = [:]
        if let propertiesJSON = lookupJSONValue(object, names: ["properties"]) {
            switch propertiesJSON {
            case .object(let propertyObjects):
                for (propertyKey, propertyJSON) in propertyObjects {
                    guard var property = UserProperty.parse(jsonValue: propertyJSON, fallbackKey: propertyKey) else { continue }
                    if property.key.isEmpty { property.key = propertyKey }
                    parsedProperties[propertyKey] = property
                }
            case .array(let propertyArray):
                for propertyJSON in propertyArray {
                    guard let property = UserProperty.parse(jsonValue: propertyJSON), !property.key.isEmpty else { continue }
                    parsedProperties[property.key] = property
                }
            default:
                break
            }
        }

        var parsedLocalization: [String: [String: String]] = [:]
        if case .object(let localizationObject)? = lookupJSONValue(object, names: ["localization"]) {
            for (language, languageJSON) in localizationObject {
                guard case .object(let translations) = languageJSON else { continue }
                var table: [String: String] = [:]
                for (translationKey, translationValue) in translations {
                    if let string = translationValue.asString {
                        table[translationKey] = string
                    }
                }
                if !table.isEmpty {
                    parsedLocalization[language] = table
                }
            }
        }

        self.init(
            supportsAudioProcessing: lookupJSONValue(object, names: ["supportsaudioprocessing", "supportsAudioProcessing"])?.asBool ?? false,
            supportsVideo: lookupJSONValue(object, names: ["supportsvideo", "supportsVideo"])?.asBool ?? false,
            properties: parsedProperties,
            localization: parsedLocalization
        )
    }

    private func localizationTable(named language: String) -> [String: String]? {
        if let exact = localization[language] { return exact }
        for (key, value) in localization where key.replacingOccurrences(of: "_", with: "-").lowercased() == language {
            return value
        }
        return nil
    }

    private func localizedValue(in table: [String: String], for key: String) -> String? {
        if let exact = table[key] { return exact }
        for (tableKey, value) in table where tableKey.lowercased() == key.lowercased() {
            return value
        }
        return nil
    }
}

public struct WallpaperProject: Codable, Sendable, Equatable {
    public var title: String
    public var description: String?
    public var type: WallpaperType
    public var file: String
    public var preview: String?
    public var workshopID: String?
    public var contentRating: String?
    public var tags: [String]
    public var visibility: String?
    public var dependency: String?
    public var general: WallpaperGeneralSettings
    public var author: String?
    public var version: Int?
    public var workshopURL: String?
    public var approved: Bool?

    public init(
        title: String = "",
        description: String? = nil,
        type: WallpaperType = .unknown,
        file: String = "",
        preview: String? = nil,
        workshopID: String? = nil,
        contentRating: String? = nil,
        tags: [String] = [],
        visibility: String? = nil,
        dependency: String? = nil,
        general: WallpaperGeneralSettings = WallpaperGeneralSettings(),
        author: String? = nil,
        version: Int? = nil,
        workshopURL: String? = nil,
        approved: Bool? = nil
    ) {
        self.title = title
        self.description = description
        self.type = type
        self.file = file
        self.preview = preview
        self.workshopID = workshopID
        self.contentRating = contentRating
        self.tags = tags
        self.visibility = visibility
        self.dependency = dependency
        self.general = general
        self.author = author
        self.version = version
        self.workshopURL = workshopURL
        self.approved = approved
    }

    public init(data: Data) throws {
        do {
            self = try JSONDecoder().decode(WallpaperProject.self, from: VFSPath.stripUTF8BOM(data))
        } catch {
            throw KabeError.invalidFormat("Unable to parse project.json: \(error.localizedDescription)")
        }
    }

    public init(jsonString: String) throws {
        guard let data = jsonString.data(using: .utf8) else {
            throw KabeError.invalidFormat("project.json string is not valid UTF-8")
        }
        try self.init(data: data)
    }

    public init(contentsOf url: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw KabeError.ioError("Unable to read project.json at \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
        try self.init(data: data)
    }

    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        guard case .object(let object) = json else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "project.json root must be an object")
            )
        }

        var parsedTags: [String] = []
        if let tagsJSON = lookupJSONValue(object, names: ["tags"]) {
            switch tagsJSON {
            case .array(let array):
                parsedTags = array.compactMap { $0.asString }
            case .string(let string):
                parsedTags = string.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            default:
                parsedTags = []
            }
        }

        let generalJSON = lookupJSONValue(object, names: ["general"])
        self.init(
            title: lookupJSONValue(object, names: ["title"])?.asString ?? "",
            description: lookupJSONValue(object, names: ["description"])?.asString,
            type: WallpaperType(rawCaseInsensitive: lookupJSONValue(object, names: ["type"])?.asString ?? ""),
            file: lookupJSONValue(object, names: ["file"])?.asString ?? "",
            preview: lookupJSONValue(object, names: ["preview"])?.asString,
            workshopID: lookupJSONValue(object, names: ["workshopid", "workshopId", "workshop_id"])?.asString,
            contentRating: lookupJSONValue(object, names: ["contentrating", "contentRating", "content_rating"])?.asString,
            tags: parsedTags,
            visibility: lookupJSONValue(object, names: ["visibility"])?.asString,
            dependency: lookupJSONValue(object, names: ["dependency"])?.asString,
            general: generalJSON.map { WallpaperGeneralSettings(jsonValue: $0) } ?? WallpaperGeneralSettings(),
            author: lookupJSONValue(object, names: ["author"])?.asString,
            version: lookupJSONValue(object, names: ["version"])?.asInt,
            workshopURL: lookupJSONValue(object, names: ["workshopurl", "workshopUrl", "workshop_url"])?.asString,
            approved: lookupJSONValue(object, names: ["approved"])?.asBool
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        try container.encode(title, forKey: DynamicCodingKey("title"))
        if let description {
            try container.encode(description, forKey: DynamicCodingKey("description"))
        }
        try container.encode(type.rawValue, forKey: DynamicCodingKey("type"))
        try container.encode(file, forKey: DynamicCodingKey("file"))
        if let preview {
            try container.encode(preview, forKey: DynamicCodingKey("preview"))
        }
        if let workshopID {
            try container.encode(workshopID, forKey: DynamicCodingKey("workshopid"))
        }
        if let contentRating {
            try container.encode(contentRating, forKey: DynamicCodingKey("contentrating"))
        }
        if !tags.isEmpty {
            try container.encode(tags, forKey: DynamicCodingKey("tags"))
        }
        if let visibility {
            try container.encode(visibility, forKey: DynamicCodingKey("visibility"))
        }
        if let dependency {
            try container.encode(dependency, forKey: DynamicCodingKey("dependency"))
        }
        try container.encode(general, forKey: DynamicCodingKey("general"))
        if let author {
            try container.encode(author, forKey: DynamicCodingKey("author"))
        }
        if let version {
            try container.encode(version, forKey: DynamicCodingKey("version"))
        }
        if let workshopURL {
            try container.encode(workshopURL, forKey: DynamicCodingKey("workshopurl"))
        }
        if let approved {
            try container.encode(approved, forKey: DynamicCodingKey("approved"))
        }
    }

    public func localizedText(_ text: String?, locale: String? = nil) -> String? {
        guard let text else { return nil }
        return general.localizedString(for: text, locale: locale) ?? text
    }

    public func localizedPropertyText(for key: String, locale: String? = nil) -> String? {
        guard let property = general.properties[key] else { return nil }
        return localizedText(property.text, locale: locale)
    }
}

public struct UserPropertySet: Codable, Sendable, Equatable {
    public private(set) var definitions: [String: UserProperty]
    public private(set) var overrides: [String: UserPropertyValue]
    public private(set) var localization: [String: [String: String]]

    public init(
        definitions: [String: UserProperty],
        overrides: [String: UserPropertyValue] = [:],
        localization: [String: [String: String]] = [:]
    ) {
        self.definitions = definitions
        self.localization = localization
        var validOverrides: [String: UserPropertyValue] = [:]
        for (key, value) in overrides {
            guard let canonicalKey = Self.canonicalKey(key, in: definitions),
                  let definition = definitions[canonicalKey],
                  let coerced = UserPropertyValueCoercion.coerce(value: value, type: definition.type) else {
                continue
            }
            validOverrides[canonicalKey] = coerced
        }
        self.overrides = validOverrides
    }

    public init(project: WallpaperProject, overrides: [String: UserPropertyValue] = [:]) {
        self.init(
            definitions: project.general.properties,
            overrides: overrides,
            localization: project.general.localization
        )
    }

    public var defaultValues: [String: UserPropertyValue] {
        var result: [String: UserPropertyValue] = [:]
        for (key, definition) in definitions {
            if let value = definition.value { result[key] = value }
        }
        return result
    }

    public var effectiveValues: [String: UserPropertyValue] {
        var result = defaultValues
        for (key, value) in overrides {
            result[key] = value
        }
        return result
    }

    public var orderedKeys: [String] {
        definitions.values.sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
        }.map(\.key)
    }

    public var visibleKeys: [String] {
        orderedKeys.filter { isVisible($0) }
    }

    public func canonicalKey(for key: String) -> String? {
        Self.canonicalKey(key, in: definitions)
    }

    public func value(for key: String) -> UserPropertyValue? {
        guard let canonicalKey = canonicalKey(for: key) else { return nil }
        if let override = overrides[canonicalKey] { return override }
        return definitions[canonicalKey]?.value
    }

    public func hasOverride(for key: String) -> Bool {
        guard let canonicalKey = canonicalKey(for: key) else { return false }
        return overrides[canonicalKey] != nil
    }

    public mutating func setValue(_ value: UserPropertyValue, for key: String) throws {
        guard let canonicalKey = canonicalKey(for: key), let definition = definitions[canonicalKey] else {
            throw KabeError.fileNotFound("Unknown user property '\(key)'")
        }
        guard definition.type != .group else {
            throw KabeError.invalidFormat("Group user property '\(key)' does not carry a value")
        }
        guard let coerced = UserPropertyValueCoercion.coerce(value: value, type: definition.type) else {
            throw KabeError.invalidFormat("Value \(value) is incompatible with user property '\(key)' of type \(definition.type.rawValue)")
        }
        overrides[canonicalKey] = coerced
    }

    public mutating func setOverride(_ value: UserPropertyValue, for key: String) throws {
        try setValue(value, for: key)
    }

    public mutating func clearOverride(for key: String) {
        guard let canonicalKey = canonicalKey(for: key) else { return }
        overrides.removeValue(forKey: canonicalKey)
    }

    public mutating func removeAllOverrides() {
        overrides.removeAll()
    }

    public func isVisible(_ key: String) -> Bool {
        guard let canonicalKey = canonicalKey(for: key), let definition = definitions[canonicalKey] else { return false }
        guard let condition = definition.condition?.trimmingCharacters(in: .whitespacesAndNewlines), !condition.isEmpty else {
            return true
        }
        return UserPropertyConditionEvaluator.evaluate(
            condition,
            values: effectiveValues,
            texts: localizedTextsMap()
        )
    }

    public func localizedText(for key: String, locale: String? = nil) -> String? {
        guard let canonicalKey = canonicalKey(for: key), let definition = definitions[canonicalKey], let text = definition.text else {
            return nil
        }
        let localized = localizedString(text, locale: locale)
        if let condition = definition.condition?.trimmingCharacters(in: .whitespacesAndNewlines),
           condition.contains(".text") {
            let texts = localizedTextsMap(locale: locale)
            let evaluated = UserPropertyConditionEvaluator.evaluateWithText(
                condition,
                key: canonicalKey,
                values: effectiveValues,
                texts: texts
            )
            if let updated = evaluated.updatedText, !updated.isEmpty {
                return updated
            }
        }
        return localized
    }

    /// Resolves all visible property keys and their dynamically evaluated localized labels in one
    /// pass, sharing a single JSContext across JS-based Wallpaper Engine conditions for fast UI updates.
    public func resolvedVisibleProperties(locale: String? = nil) -> [(key: String, text: String?)] {
        let values = effectiveValues
        let texts = localizedTextsMap(locale: locale)
        var jsContext: JSContext?
        var results: [(key: String, text: String?)] = []
        results.reserveCapacity(orderedKeys.count)

        for key in orderedKeys {
            guard let definition = definitions[key] else { continue }
            let baseText = texts[key]
            guard let condition = definition.condition?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !condition.isEmpty else {
                results.append((key: key, text: baseText))
                continue
            }
            if !condition.contains("?"), !condition.contains(".text"),
               let fast = UserPropertyConditionEvaluator.evaluateFast(condition, values: values) {
                if fast {
                    results.append((key: key, text: baseText))
                }
                continue
            }
            if jsContext == nil {
                jsContext = UserPropertyConditionEvaluator.makeJavaScriptContext(values: values, texts: texts)
            }
            if let ctx = jsContext {
                let evaluated = UserPropertyConditionEvaluator.evaluateInContext(
                    ctx, condition: condition, key: key, originalText: baseText
                )
                if evaluated.visible {
                    results.append((key: key, text: evaluated.updatedText ?? baseText))
                }
            }
        }
        return results
    }

    private func localizedTextsMap(locale: String? = nil) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(definitions.count)
        for (key, def) in definitions {
            if let raw = def.text {
                result[key] = localizedString(raw, locale: locale)
            }
        }
        return result
    }

    public func localizedOptionLabel(for option: UserPropertyOption, locale: String? = nil) -> String {
        localizedString(option.label, locale: locale)
    }

    public func localizedString(_ text: String, locale: String? = nil) -> String {
        let settings = WallpaperGeneralSettings(
            supportsAudioProcessing: false,
            supportsVideo: false,
            properties: [:],
            localization: localization
        )
        return settings.localizedString(for: text, locale: locale) ?? text
    }

    private static func canonicalKey(_ key: String, in definitions: [String: UserProperty]) -> String? {
        if definitions[key] != nil { return key }
        for definitionKey in definitions.keys where definitionKey.caseInsensitiveCompare(key) == .orderedSame {
            return definitionKey
        }
        return nil
    }
}

public enum UserPropertyConditionEvaluator {
    public static func evaluate(
        _ condition: String,
        values: [String: UserPropertyValue],
        texts: [String: String] = [:]
    ) -> Bool {
        evaluateWithText(condition, key: nil, values: values, texts: texts).visible
    }

    public static func evaluateWithText(
        _ condition: String,
        key: String?,
        values: [String: UserPropertyValue],
        texts: [String: String] = [:]
    ) -> (visible: Bool, updatedText: String?) {
        let trimmed = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (true, nil) }
        if !trimmed.contains("?"), !trimmed.contains(".text") {
            do {
                let tokens = try ConditionLexer.lex(trimmed)
                var parser = ConditionParser(tokens: tokens, values: values)
                return (try parser.parse(), nil)
            } catch {
                // Fall through to JavaScriptCore for valid Wallpaper Engine JS conditions
                // (e.g., ternary expressions or string method checks).
            }
        }
        return evaluateJavaScriptCondition(trimmed, key: key, values: values, texts: texts)
    }

    fileprivate static func evaluateFast(_ trimmed: String, values: [String: UserPropertyValue]) -> Bool? {
        do {
            let tokens = try ConditionLexer.lex(trimmed)
            var parser = ConditionParser(tokens: tokens, values: values)
            return try parser.parse()
        } catch {
            return nil
        }
    }

    fileprivate static func makeJavaScriptContext(
        values: [String: UserPropertyValue],
        texts: [String: String]
    ) -> JSContext? {
        guard let context = JSContext() else { return nil }
        var allKeys = Set(values.keys)
        allKeys.formUnion(texts.keys)
        for propKey in allKeys {
            var entry: [String: Any] = ["text": texts[propKey] ?? ""]
            if let value = values[propKey] {
                switch value {
                case .bool(let b): entry["value"] = b
                case .number(let n): entry["value"] = n
                case .string(let s): entry["value"] = s
                case .color(let r, let g, let b):
                    entry["value"] = [
                        UserPropertyValueCoercion.formatNumber(r),
                        UserPropertyValueCoercion.formatNumber(g),
                        UserPropertyValueCoercion.formatNumber(b),
                    ].joined(separator: " ")
                }
            }
            context.setObject(entry, forKeyedSubscript: propKey as NSString)
        }
        return context
    }

    fileprivate static func evaluateInContext(
        _ context: JSContext,
        condition: String,
        key: String?,
        originalText: String?
    ) -> (visible: Bool, updatedText: String?) {
        var didThrow = false
        context.exceptionHandler = { _, _ in didThrow = true }
        guard let result = context.evaluateScript("(\(condition))"), !didThrow else {
            return (false, nil)
        }
        let visible = result.toBool()
        var updatedText: String?
        if let key, let obj = context.objectForKeyedSubscript(key), !obj.isUndefined, !obj.isNull {
            let textValue = obj.forProperty("text")
            if let textValue, textValue.isString, let str = textValue.toString(), str != originalText {
                updatedText = str
            }
        }
        return (visible, updatedText)
    }

    private static func evaluateJavaScriptCondition(
        _ condition: String,
        key: String?,
        values: [String: UserPropertyValue],
        texts: [String: String]
    ) -> (visible: Bool, updatedText: String?) {
        guard let context = makeJavaScriptContext(values: values, texts: texts) else { return (false, nil) }
        return evaluateInContext(context, condition: condition, key: key, originalText: key.flatMap { texts[$0] })
    }
}

private indirect enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unsupported JSON value")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .bool(let bool):
            var container = encoder.singleValueContainer()
            try container.encode(bool)
        case .number(let number):
            var container = encoder.singleValueContainer()
            try container.encode(number)
        case .string(let string):
            var container = encoder.singleValueContainer()
            try container.encode(string)
        case .array(let array):
            var container = encoder.unkeyedContainer()
            for value in array { try container.encode(value) }
        case .object(let object):
            var container = encoder.container(keyedBy: DynamicCodingKey.self)
            for (key, value) in object {
                try container.encode(value, forKey: DynamicCodingKey(key))
            }
        }
    }

    var asString: String? {
        switch self {
        case .string(let string): return string
        case .number(let number): return UserPropertyValueCoercion.formatNumber(number)
        case .bool(let bool): return bool ? "true" : "false"
        case .null, .array, .object: return nil
        }
    }

    var asDouble: Double? {
        switch self {
        case .number(let number): return number
        case .string(let string): return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool(let bool): return bool ? 1 : 0
        case .null, .array, .object: return nil
        }
    }

    var asInt: Int? {
        guard let double = asDouble,
              double.isFinite,
              double.rounded() == double,
              double <= Double(Int.max),
              double >= Double(Int.min) else {
            return nil
        }
        return Int(double)
    }

    var asBool: Bool? {
        switch self {
        case .bool(let bool): return bool
        case .number(let number): return number != 0
        case .string(let string):
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "on": return true
            case "false", "0", "no", "off": return false
            default: return nil
            }
        case .null, .array, .object: return nil
        }
    }
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

private func lookupJSONValue(_ object: [String: JSONValue], names: [String]) -> JSONValue? {
    for name in names {
        if let value = object[name] { return value }
    }
    let lowercasedNames = Set(names.map { $0.lowercased() })
    for (key, value) in object where lowercasedNames.contains(key.lowercased()) {
        return value
    }
    return nil
}

private func encodePrimitiveUserPropertyValue(
    _ value: UserPropertyValue,
    into container: inout KeyedEncodingContainer<DynamicCodingKey>,
    forKey key: DynamicCodingKey
) throws {
    switch value {
    case .bool(let bool):
        try container.encode(bool, forKey: key)
    case .number(let number):
        try container.encode(number, forKey: key)
    case .color(let red, let green, let blue):
        let string = [
            UserPropertyValueCoercion.formatNumber(red),
            UserPropertyValueCoercion.formatNumber(green),
            UserPropertyValueCoercion.formatNumber(blue),
        ].joined(separator: " ")
        try container.encode(string, forKey: key)
    case .string(let string):
        try container.encode(string, forKey: key)
    }
}

private enum UserPropertyValueCoercion {
    static func primitive(jsonValue: JSONValue) -> UserPropertyValue? {
        switch jsonValue {
        case .bool(let bool): return .bool(bool)
        case .number(let number): return .number(number)
        case .string(let string): return .string(string)
        case .null, .array, .object: return nil
        }
    }

    static func coerce(jsonValue: JSONValue, type: UserPropertyType) -> UserPropertyValue? {
        switch type {
        case .bool:
            return jsonValue.asBool.map { .bool($0) }
        case .slider:
            return jsonValue.asDouble.map { .number($0) }
        case .color:
            return coerceColor(jsonValue: jsonValue)
        case .combo:
            return primitive(jsonValue: jsonValue)
        case .text, .textinput, .file, .directory, .scenetexture, .texture, .usershortcut, .group, .unknown:
            return jsonValue.asString.map { .string($0) }
        }
    }

    static func coerce(value: UserPropertyValue, type: UserPropertyType) -> UserPropertyValue? {
        switch type {
        case .bool:
            switch value {
            case .bool: return value
            case .number(let number): return .bool(number != 0)
            case .string(let string):
                guard let bool = JSONValue.string(string).asBool else { return nil }
                return .bool(bool)
            case .color: return nil
            }
        case .slider:
            switch value {
            case .number: return value
            case .string(let string):
                guard let number = Double(string.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
                return .number(number)
            case .bool(let bool): return .number(bool ? 1 : 0)
            case .color: return nil
            }
        case .color:
            switch value {
            case .color: return value
            case .string(let string): return parseColor(string)
            case .bool, .number: return nil
            }
        case .combo:
            switch value {
            case .bool, .number, .string: return value
            case .color(let red, let green, let blue):
                return .string([formatNumber(red), formatNumber(green), formatNumber(blue)].joined(separator: " "))
            }
        case .text, .textinput, .file, .directory, .scenetexture, .texture, .usershortcut:
            switch value {
            case .string: return value
            case .number(let number): return .string(formatNumber(number))
            case .bool(let bool): return .string(bool ? "true" : "false")
            case .color(let red, let green, let blue):
                return .string([formatNumber(red), formatNumber(green), formatNumber(blue)].joined(separator: " "))
            }
        case .group:
            return nil
        case .unknown:
            return value
        }
    }

    static func parseColor(_ raw: String) -> UserPropertyValue? {
        if let parsed = UserPropertyValue.parseColorString(raw) { return parsed }
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        if hex.lowercased().hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count == 6 || hex.count == 8, let packed = UInt64(hex, radix: 16) else { return nil }
        let shift = hex.count == 8 ? 8 : 0
        let red = Double((packed >> UInt64(shift + 16)) & 0xff) / 255.0
        let green = Double((packed >> UInt64(shift + 8)) & 0xff) / 255.0
        let blue = Double((packed >> UInt64(shift)) & 0xff) / 255.0
        return .color(r: red, g: green, b: blue)
    }

    static func formatNumber(_ number: Double) -> String {
        guard number.isFinite else { return "0" }
        if number.rounded() == number, number <= Double(Int64.max), number >= Double(Int64.min) {
            return String(Int64(number))
        }
        return String(number)
    }

    private static func coerceColor(jsonValue: JSONValue) -> UserPropertyValue? {
        switch jsonValue {
        case .string(let string):
            return parseColor(string)
        case .array(let array):
            let components = array.compactMap(\.asDouble)
            guard components.count >= 3 else { return nil }
            return .color(r: components[0], g: components[1], b: components[2])
        case .object(let object):
            guard let red = lookupJSONValue(object, names: ["r", "red"])?.asDouble,
                  let green = lookupJSONValue(object, names: ["g", "green"])?.asDouble,
                  let blue = lookupJSONValue(object, names: ["b", "blue"])?.asDouble else {
                return nil
            }
            return .color(r: red, g: green, b: blue)
        case .null, .bool, .number:
            return nil
        }
    }
}

private enum ConditionValue: Equatable {
    case bool(Bool)
    case number(Double)
    case string(String)
    case null
}

private enum ConditionToken: Equatable {
    case identifier(String)
    case number(Double)
    case string(String)
    case bool(Bool)
    case null
    case equal
    case notEqual
    case less
    case lessEqual
    case greater
    case greaterEqual
    case and
    case or
    case not
    case leftParenthesis
    case rightParenthesis
    case dot
    case end
}

private enum ConditionParseError: Error {
    case unexpectedCharacter(Character)
    case unterminatedString
    case invalidNumber(String)
    case unexpectedToken
    case expectedIdentifier
    case expectedRightParenthesis
}

private enum ConditionLexer {
    static func lex(_ input: String) throws -> [ConditionToken] {
        var tokens: [ConditionToken] = []
        var index = input.startIndex

        while index < input.endIndex {
            let character = input[index]
            if character.isWhitespace {
                index = input.index(after: index)
                continue
            }

            if character == "\"" || character == "'" {
                let result = try lexString(input, startingAt: index)
                tokens.append(.string(result.value))
                index = result.endIndex
                continue
            }

            if character.isNumber || (character == "-" && nextCharacterIsDigit(in: input, after: index)) {
                let result = try lexNumber(input, startingAt: index)
                tokens.append(.number(result.value))
                index = result.endIndex
                continue
            }

            if character.isLetter || character == "_" || character == "$" {
                var end = input.index(after: index)
                while end < input.endIndex {
                    let next = input[end]
                    guard next.isLetter || next.isNumber || next == "_" || next == "$" else { break }
                    end = input.index(after: end)
                }
                let word = String(input[index..<end])
                switch word.lowercased() {
                case "true": tokens.append(.bool(true))
                case "false": tokens.append(.bool(false))
                case "null", "nil", "undefined": tokens.append(.null)
                case "and": tokens.append(.and)
                case "or": tokens.append(.or)
                case "not": tokens.append(.not)
                default: tokens.append(.identifier(word))
                }
                index = end
                continue
            }

            let remaining = input[index...]
            if remaining.hasPrefix("===") {
                tokens.append(.equal)
                index = input.index(index, offsetBy: 3)
            } else if remaining.hasPrefix("!==") {
                tokens.append(.notEqual)
                index = input.index(index, offsetBy: 3)
            } else if remaining.hasPrefix("==") {
                tokens.append(.equal)
                index = input.index(index, offsetBy: 2)
            } else if remaining.hasPrefix("!=") {
                tokens.append(.notEqual)
                index = input.index(index, offsetBy: 2)
            } else if remaining.hasPrefix("<=") {
                tokens.append(.lessEqual)
                index = input.index(index, offsetBy: 2)
            } else if remaining.hasPrefix(">=") {
                tokens.append(.greaterEqual)
                index = input.index(index, offsetBy: 2)
            } else if remaining.hasPrefix("&&") {
                tokens.append(.and)
                index = input.index(index, offsetBy: 2)
            } else if remaining.hasPrefix("||") {
                tokens.append(.or)
                index = input.index(index, offsetBy: 2)
            } else if character == "<" {
                tokens.append(.less)
                index = input.index(after: index)
            } else if character == ">" {
                tokens.append(.greater)
                index = input.index(after: index)
            } else if character == "!" {
                tokens.append(.not)
                index = input.index(after: index)
            } else if character == "(" {
                tokens.append(.leftParenthesis)
                index = input.index(after: index)
            } else if character == ")" {
                tokens.append(.rightParenthesis)
                index = input.index(after: index)
            } else if character == "." {
                tokens.append(.dot)
                index = input.index(after: index)
            } else {
                throw ConditionParseError.unexpectedCharacter(character)
            }
        }

        tokens.append(.end)
        return tokens
    }

    private static func lexString(_ input: String, startingAt start: String.Index) throws -> (value: String, endIndex: String.Index) {
        let quote = input[start]
        var result = ""
        var index = input.index(after: start)
        while index < input.endIndex {
            let character = input[index]
            if character == quote {
                return (result, input.index(after: index))
            }
            if character == "\\" {
                let nextIndex = input.index(after: index)
                guard nextIndex < input.endIndex else { throw ConditionParseError.unterminatedString }
                let escaped = input[nextIndex]
                switch escaped {
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                default: result.append(escaped)
                }
                index = input.index(after: nextIndex)
            } else {
                result.append(character)
                index = input.index(after: index)
            }
        }
        throw ConditionParseError.unterminatedString
    }

    private static func lexNumber(_ input: String, startingAt start: String.Index) throws -> (value: Double, endIndex: String.Index) {
        var index = start
        if input[index] == "-" { index = input.index(after: index) }

        while index < input.endIndex, input[index].isNumber {
            index = input.index(after: index)
        }
        if index < input.endIndex, input[index] == "." {
            index = input.index(after: index)
            while index < input.endIndex, input[index].isNumber {
                index = input.index(after: index)
            }
        }
        if index < input.endIndex, input[index] == "e" || input[index] == "E" {
            let exponentStart = index
            index = input.index(after: index)
            if index < input.endIndex, input[index] == "+" || input[index] == "-" {
                index = input.index(after: index)
            }
            guard index < input.endIndex, input[index].isNumber else {
                index = exponentStart
                let text = String(input[start..<index])
                guard let value = Double(text) else { throw ConditionParseError.invalidNumber(text) }
                return (value, index)
            }
            while index < input.endIndex, input[index].isNumber {
                index = input.index(after: index)
            }
        }

        let text = String(input[start..<index])
        guard let value = Double(text) else { throw ConditionParseError.invalidNumber(text) }
        return (value, index)
    }

    private static func nextCharacterIsDigit(in input: String, after index: String.Index) -> Bool {
        let next = input.index(after: index)
        guard next < input.endIndex else { return false }
        return input[next].isNumber
    }
}

private struct ConditionParser {
    let tokens: [ConditionToken]
    let values: [String: UserPropertyValue]
    var index = 0

    mutating func parse() throws -> Bool {
        let value = try parseOr()
        guard currentToken == .end else { throw ConditionParseError.unexpectedToken }
        return truthy(value)
    }

    var currentToken: ConditionToken {
        tokens[min(index, tokens.count - 1)]
    }

    mutating func advance() {
        index += 1
    }

    mutating func parseOr() throws -> ConditionValue {
        var left = try parseAnd()
        while currentToken == .or {
            advance()
            let right = try parseAnd()
            left = .bool(truthy(left) || truthy(right))
        }
        return left
    }

    mutating func parseAnd() throws -> ConditionValue {
        var left = try parseEquality()
        while currentToken == .and {
            advance()
            let right = try parseEquality()
            left = .bool(truthy(left) && truthy(right))
        }
        return left
    }

    mutating func parseEquality() throws -> ConditionValue {
        var left = try parseComparison()
        while currentToken == .equal || currentToken == .notEqual {
            let isEquality = currentToken == .equal
            advance()
            let right = try parseComparison()
            let equal = valuesEqual(left, right)
            left = .bool(isEquality ? equal : !equal)
        }
        return left
    }

    mutating func parseComparison() throws -> ConditionValue {
        var left = try parseUnary()
        while currentToken == .less || currentToken == .lessEqual || currentToken == .greater || currentToken == .greaterEqual {
            let operation = currentToken
            advance()
            let right = try parseUnary()
            left = .bool(compare(left, right, operation: operation))
        }
        return left
    }

    mutating func parseUnary() throws -> ConditionValue {
        if currentToken == .not {
            advance()
            return .bool(!truthy(try parseUnary()))
        }
        return try parsePrimary()
    }

    mutating func parsePrimary() throws -> ConditionValue {
        let token = currentToken
        switch token {
        case .number(let number):
            advance()
            return .number(number)
        case .string(let string):
            advance()
            return .string(string)
        case .bool(let bool):
            advance()
            return .bool(bool)
        case .null:
            advance()
            return .null
        case .identifier(let identifier):
            advance()
            if currentToken == .dot {
                advance()
                guard case .identifier(let member) = currentToken else { throw ConditionParseError.expectedIdentifier }
                guard member.lowercased() == "value" else { throw ConditionParseError.unexpectedToken }
                advance()
            }
            return lookupValue(named: identifier)
        case .leftParenthesis:
            advance()
            let value = try parseOr()
            guard currentToken == .rightParenthesis else { throw ConditionParseError.expectedRightParenthesis }
            advance()
            return value
        default:
            throw ConditionParseError.unexpectedToken
        }
    }

    func lookupValue(named name: String) -> ConditionValue {
        if let value = values[name] { return conditionValue(from: value) }
        for (key, value) in values where key.caseInsensitiveCompare(name) == .orderedSame {
            return conditionValue(from: value)
        }
        return .null
    }

    func conditionValue(from value: UserPropertyValue) -> ConditionValue {
        switch value {
        case .bool(let bool): return .bool(bool)
        case .number(let number): return .number(number)
        case .string(let string): return .string(string)
        case .color(let red, let green, let blue):
            return .string([
                UserPropertyValueCoercion.formatNumber(red),
                UserPropertyValueCoercion.formatNumber(green),
                UserPropertyValueCoercion.formatNumber(blue),
            ].joined(separator: " "))
        }
    }

    func truthy(_ value: ConditionValue) -> Bool {
        switch value {
        case .bool(let bool): return bool
        case .number(let number): return number != 0
        case .string(let string): return !string.isEmpty
        case .null: return false
        }
    }

    func numericValue(_ value: ConditionValue) -> Double? {
        switch value {
        case .number(let number): return number
        case .string(let string): return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool(let bool): return bool ? 1 : 0
        case .null: return nil
        }
    }

    func stringValue(_ value: ConditionValue) -> String? {
        switch value {
        case .string(let string): return string
        case .number(let number): return UserPropertyValueCoercion.formatNumber(number)
        case .bool(let bool): return bool ? "true" : "false"
        case .null: return nil
        }
    }

    func valuesEqual(_ left: ConditionValue, _ right: ConditionValue) -> Bool {
        if left == .null || right == .null { return left == right }
        if left == right { return true }
        if let leftNumber = numericValue(left), let rightNumber = numericValue(right) {
            return leftNumber == rightNumber
        }
        if let leftString = stringValue(left), let rightString = stringValue(right) {
            return leftString == rightString
        }
        return false
    }

    func compare(_ left: ConditionValue, _ right: ConditionValue, operation: ConditionToken) -> Bool {
        if let leftNumber = numericValue(left), let rightNumber = numericValue(right) {
            switch operation {
            case .less: return leftNumber < rightNumber
            case .lessEqual: return leftNumber <= rightNumber
            case .greater: return leftNumber > rightNumber
            case .greaterEqual: return leftNumber >= rightNumber
            default: return false
            }
        }
        if case .string(let leftString) = left, case .string(let rightString) = right {
            switch operation {
            case .less: return leftString < rightString
            case .lessEqual: return leftString <= rightString
            case .greater: return leftString > rightString
            case .greaterEqual: return leftString >= rightString
            default: return false
            }
        }
        return false
    }
}
