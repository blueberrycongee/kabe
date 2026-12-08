import Foundation
@preconcurrency import JavaScriptCore

/// Target binding context for `thisObject` inside a SceneScript instance.
public enum ScriptObjectTarget: Sendable, Equatable {
    case automatic
    case layer
    case effect
    case scene
    case none
}

/// Output of ES-module preprocessing for Wallpaper Engine SceneScript sources.
internal struct PreprocessedScript: Sendable {
    let wrappedSource: String
    let exportedBindings: [(exportName: String, localName: String)]
    let workshopIDHint: String?
}

/// Lightweight ES-module preprocessor that isolates each SceneScript inside an IIFE closure
/// while preserving `export function`, `export var/let/const`, `export { ... }`, and `export default`.
internal enum SceneScriptPreprocessor {
    private static let standardLifecycleExports: [String] = [
        "scriptProperties",
        "init",
        "update",
        "applyUserProperties",
        "cursorMove",
        "cursorDown",
        "cursorUp",
        "cursorClick",
        "cursorEnter",
        "cursorLeave",
        "mediaStatusChanged",
        "mediaPropertiesChanged",
        "mediaThumbnailChanged",
        "__workshopId",
    ]

    static func preprocess(_ source: String) -> PreprocessedScript {
        let chars = Array(source.unicodeScalars)
        let count = chars.count
        var output = ""
        output.reserveCapacity(source.count + 512)

        var exports: [(exportName: String, localName: String)] = []
        var seenExports = Set<String>()

        func recordExport(exportName: String, localName: String) {
            guard !exportName.isEmpty, !localName.isEmpty else { return }
            if seenExports.insert(exportName).inserted {
                exports.append((exportName: exportName, localName: localName))
            }
        }

        var i = 0
        var atStatementStart = true
        var parenDepth = 0
        var bracketDepth = 0

        while i < count {
            let c = chars[i]

            // Skip line comments
            if c == "/", i + 1 < count, chars[i + 1] == "/" {
                while i < count, chars[i] != "\n" {
                    output.unicodeScalars.append(chars[i])
                    i += 1
                }
                continue
            }

            // Skip block comments
            if c == "/", i + 1 < count, chars[i + 1] == "*" {
                output.append("/*")
                i += 2
                while i < count {
                    if chars[i] == "*", i + 1 < count, chars[i + 1] == "/" {
                        output.append("*/")
                        i += 2
                        break
                    }
                    output.unicodeScalars.append(chars[i])
                    i += 1
                }
                continue
            }

            // Skip string / template literals
            if c == "'" || c == "\"" || c == "`" {
                let quote = c
                output.unicodeScalars.append(c)
                i += 1
                while i < count {
                    let ch = chars[i]
                    output.unicodeScalars.append(ch)
                    i += 1
                    if ch == "\\" {
                        if i < count {
                            output.unicodeScalars.append(chars[i])
                            i += 1
                        }
                        continue
                    }
                    if ch == quote {
                        break
                    }
                }
                atStatementStart = false
                continue
            }

            // Track delimiters
            if c == "(" {
                parenDepth += 1
                atStatementStart = false
                output.unicodeScalars.append(c)
                i += 1
                continue
            }
            if c == ")" {
                parenDepth = max(0, parenDepth - 1)
                atStatementStart = false
                output.unicodeScalars.append(c)
                i += 1
                continue
            }
            if c == "[" {
                bracketDepth += 1
                atStatementStart = false
                output.unicodeScalars.append(c)
                i += 1
                continue
            }
            if c == "]" {
                bracketDepth = max(0, bracketDepth - 1)
                atStatementStart = false
                output.unicodeScalars.append(c)
                i += 1
                continue
            }
            if c == ";" || c == "{" || c == "}" {
                atStatementStart = true
                output.unicodeScalars.append(c)
                i += 1
                continue
            }
            if c == "\n" || c == "\r" {
                if parenDepth == 0 && bracketDepth == 0 {
                    atStatementStart = true
                }
                output.unicodeScalars.append(c)
                i += 1
                continue
            }
            if c == " " || c == "\t" {
                output.unicodeScalars.append(c)
                i += 1
                continue
            }

            // Check for `export` or `import` at top-level statement boundary
            if atStatementStart, parenDepth == 0, bracketDepth == 0 {
                if matchKeyword("export", in: chars, at: i) {
                    var cursor = skipWhitespaceAndComments(in: chars, from: i + 6)
                    if cursor < count, chars[cursor] == "{" {
                        // export { a, b as c }
                        if let closeIdx = findMatchingBrace(in: chars, openAt: cursor) {
                            let inner = String(String.UnicodeScalarView(chars[(cursor + 1)..<closeIdx]))
                            for clause in inner.split(separator: ",") {
                                let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty { continue }
                                let parts = trimmed.components(separatedBy: " as ")
                                if parts.count == 2 {
                                    let local = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                                    let alias = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                                    recordExport(exportName: alias, localName: local)
                                } else {
                                    recordExport(exportName: trimmed, localName: trimmed)
                                }
                            }
                            var endIdx = closeIdx + 1
                            while endIdx < count, (chars[endIdx] == " " || chars[endIdx] == "\t") {
                                endIdx += 1
                            }
                            if endIdx < count, chars[endIdx] == ";" {
                                endIdx += 1
                            }
                            // Preserve newlines if any occurred inside `export { ... }`
                            for k in i..<endIdx where chars[k] == "\n" {
                                output.append("\n")
                            }
                            i = endIdx
                            atStatementStart = true
                            continue
                        }
                    } else if matchKeyword("default", in: chars, at: cursor) {
                        cursor = skipWhitespaceAndComments(in: chars, from: cursor + 7)
                        output.append("const __kabeDefaultExport = ")
                        recordExport(exportName: "default", localName: "__kabeDefaultExport")
                        i = cursor
                        atStatementStart = false
                        continue
                    } else if matchKeyword("async", in: chars, at: cursor) {
                        let afterAsync = skipWhitespaceAndComments(in: chars, from: cursor + 5)
                        if matchKeyword("function", in: chars, at: afterAsync) {
                            var fnCursor = skipWhitespaceAndComments(in: chars, from: afterAsync + 8)
                            if fnCursor < count, chars[fnCursor] == "*" {
                                fnCursor = skipWhitespaceAndComments(in: chars, from: fnCursor + 1)
                            }
                            if let name = readIdentifier(in: chars, at: fnCursor) {
                                recordExport(exportName: name, localName: name)
                            }
                        }
                        i = cursor
                        atStatementStart = false
                        continue
                    } else if matchKeyword("function", in: chars, at: cursor) {
                        var fnCursor = skipWhitespaceAndComments(in: chars, from: cursor + 8)
                        if fnCursor < count, chars[fnCursor] == "*" {
                            fnCursor = skipWhitespaceAndComments(in: chars, from: fnCursor + 1)
                        }
                        if let name = readIdentifier(in: chars, at: fnCursor) {
                            recordExport(exportName: name, localName: name)
                        }
                        i = cursor
                        atStatementStart = false
                        continue
                    } else if matchKeyword("class", in: chars, at: cursor) {
                        let clsCursor = skipWhitespaceAndComments(in: chars, from: cursor + 5)
                        if let name = readIdentifier(in: chars, at: clsCursor) {
                            recordExport(exportName: name, localName: name)
                        }
                        i = cursor
                        atStatementStart = false
                        continue
                    } else if matchKeyword("var", in: chars, at: cursor)
                        || matchKeyword("let", in: chars, at: cursor)
                        || matchKeyword("const", in: chars, at: cursor) {
                        let kwLen = matchKeyword("const", in: chars, at: cursor) ? 5 : 3
                        let declCursor = skipWhitespaceAndComments(in: chars, from: cursor + kwLen)
                        if let name = readIdentifier(in: chars, at: declCursor) {
                            recordExport(exportName: name, localName: name)
                        }
                        i = cursor
                        atStatementStart = false
                        continue
                    }
                } else if matchKeyword("import", in: chars, at: i) {
                    // Rewrite ES imports of WPE stdlib modules (`WEMath`, `WEColor`, `WEVector`) and comment out unknown imports.
                    let afterImport = skipWhitespaceAndComments(in: chars, from: i + 6)
                    if afterImport < count, chars[afterImport] != "(" {
                        let stmtStart = i
                        while i < count, chars[i] != ";", chars[i] != "\n" {
                            i += 1
                        }
                        let rawStmt = String(String.UnicodeScalarView(chars[stmtStart..<i]))
                        if i < count, chars[i] == ";" {
                            i += 1
                        }
                        if let rewritten = rewriteStdlibImport(rawStmt) {
                            output.append(rewritten)
                        } else {
                            output.append("/* \(rawStmt) */")
                        }
                        atStatementStart = true
                        continue
                    }
                }
            }

            atStatementStart = false
            output.unicodeScalars.append(c)
            i += 1
        }

        // Ensure all standard lifecycle functions / scriptProperties are captured even if declared without `export`
        for name in standardLifecycleExports {
            recordExport(exportName: name, localName: name)
        }

        var footer = "\nconst __kabeExports = {};\n"
        for pair in exports {
            footer += "if (typeof \(pair.localName) !== 'undefined') __kabeExports[\"\(pair.exportName)\"] = \(pair.localName);\n"
        }
        footer += "return __kabeExports;\n"

        let wrapped = """
        (function(thisLayer, thisObject, thisEffect, thisScene, createScriptProperties) {
        \(output)
        \(footer)
        })
        """

        let workshopIDHint = extractWorkshopIDHint(from: source)
        return PreprocessedScript(wrappedSource: wrapped, exportedBindings: exports, workshopIDHint: workshopIDHint)
    }

    private static func extractWorkshopIDHint(from source: String) -> String? {
        guard let range = source.range(of: "__workshopId") else { return nil }
        let tail = source[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
        guard tail.first == "=" else { return nil }
        let afterEq = tail.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        guard let quote = afterEq.first, quote == "'" || quote == "\"" else {
            let digits = afterEq.prefix(while: { $0.isNumber })
            return digits.isEmpty ? nil : String(digits)
        }
        let body = afterEq.dropFirst()
        guard let end = body.firstIndex(of: quote) else { return nil }
        let value = String(body[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func rewriteStdlibImport(_ rawStatement: String) -> String? {
        let knownModules = ["WEMath", "WEColor", "WEVector"]
        guard let fromRange = rawStatement.range(of: " from ") else { return nil }
        let modulePart = rawStatement[fromRange.upperBound...]
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t;'\""))
        guard knownModules.contains(modulePart) else { return nil }
        let bindingPart = rawStatement[..<fromRange.lowerBound]
            .replacingOccurrences(of: "import", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if bindingPart.hasPrefix("* as ") {
            let alias = bindingPart.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else { return nil }
            if alias == modulePart { return "/* \(rawStatement) */" }
            return "const \(alias) = \(modulePart);"
        }
        if bindingPart.hasPrefix("{"), bindingPart.hasSuffix("}") {
            let inner = bindingPart.dropFirst().dropLast()
            let mapped = inner.split(separator: ",").map { piece -> String in
                let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = trimmed.components(separatedBy: " as ")
                if parts.count == 2 {
                    return "\(parts[0].trimmingCharacters(in: .whitespaces)): \(parts[1].trimmingCharacters(in: .whitespaces))"
                }
                return trimmed
            }.joined(separator: ", ")
            return "const { \(mapped) } = \(modulePart);"
        }
        if !bindingPart.isEmpty, bindingPart != modulePart {
            return "const \(bindingPart) = \(modulePart);"
        }
        return nil
    }

    private static func isIdentifierStart(_ s: UnicodeScalar) -> Bool {
        (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || s == "_" || s == "$"
    }

    private static func isIdentifierContinue(_ s: UnicodeScalar) -> Bool {
        isIdentifierStart(s) || (s >= "0" && s <= "9")
    }

    private static func matchKeyword(_ keyword: String, in chars: [UnicodeScalar], at index: Int) -> Bool {
        let kw = Array(keyword.unicodeScalars)
        guard index + kw.count <= chars.count else { return false }
        if index > 0 && isIdentifierContinue(chars[index - 1]) {
            return false
        }
        for offset in 0..<kw.count {
            if chars[index + offset] != kw[offset] {
                return false
            }
        }
        let after = index + kw.count
        if after < chars.count && isIdentifierContinue(chars[after]) {
            return false
        }
        return true
    }

    private static func skipWhitespaceAndComments(in chars: [UnicodeScalar], from index: Int) -> Int {
        var i = index
        while i < chars.count {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                i += 1
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                i += 2
                while i < chars.count, chars[i] != "\n" { i += 1 }
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i < chars.count {
                    if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                        i += 2
                        break
                    }
                    i += 1
                }
            } else {
                break
            }
        }
        return i
    }

    private static func readIdentifier(in chars: [UnicodeScalar], at index: Int) -> String? {
        guard index < chars.count, isIdentifierStart(chars[index]) else { return nil }
        var end = index + 1
        while end < chars.count, isIdentifierContinue(chars[end]) {
            end += 1
        }
        return String(String.UnicodeScalarView(chars[index..<end]))
    }

    private static func findMatchingBrace(in chars: [UnicodeScalar], openAt index: Int) -> Int? {
        guard index < chars.count, chars[index] == "{" else { return nil }
        var depth = 0
        var i = index
        while i < chars.count {
            let c = chars[i]
            if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }
}

/// An isolated SceneScript instance bound to a property, layer, effect, or scene.
public final class ScriptInstance: @unchecked Sendable {
    public let id: String
    public let layerID: Int?
    public let workshopID: String?

    internal let updateFn: JSValue?
    internal let initFn: JSValue?
    internal let applyUserPropertiesFn: JSValue?
    internal let cursorMoveFn: JSValue?
    internal let cursorDownFn: JSValue?
    internal let cursorUpFn: JSValue?
    internal let cursorClickFn: JSValue?
    internal let cursorEnterFn: JSValue?
    internal let cursorLeaveFn: JSValue?
    internal let mediaStatusChangedFn: JSValue?
    internal let mediaPropertiesChangedFn: JSValue?
    internal let mediaThumbnailChangedFn: JSValue?

    public let hasInit: Bool
    public let hasUpdate: Bool
    public let hasCursorEventHandlers: Bool
    internal let hasCursorMoveHandler: Bool
    internal let hasCursorDownHandler: Bool
    internal let hasCursorUpHandler: Bool
    internal let hasCursorClickHandler: Bool
    internal let hasCursorEnterHandler: Bool
    internal let hasCursorLeaveHandler: Bool
    internal let hasMediaStatusChangedHandler: Bool
    internal let hasMediaPropertiesChangedHandler: Bool
    internal let hasMediaThumbnailChangedHandler: Bool

    public var hasCursorHandlers: Bool { hasCursorEventHandlers }

    private weak var engine: SceneScriptEngine?
    private weak var boundLayer: (any ScriptLayerProxy)?
    private let fallbackLayerName: String?
    private let exportsValue: JSValue?
    private var lastCapturedError: String?

    public var layerName: String? {
        boundLayer?.name ?? fallbackLayerName
    }

    internal init(
        id: String,
        engine: SceneScriptEngine,
        exportsValue: JSValue?,
        initialError: String?,
        layer: (any ScriptLayerProxy)? = nil,
        workshopIDHint: String? = nil
    ) {
        let updateFn = Self.exportedFunction(named: "update", from: exportsValue, in: engine)
        let initFn = Self.exportedFunction(named: "init", from: exportsValue, in: engine)
        let applyUserPropertiesFn = Self.exportedFunction(named: "applyUserProperties", from: exportsValue, in: engine)
        let cursorMoveFn = Self.exportedFunction(named: "cursorMove", from: exportsValue, in: engine)
        let cursorDownFn = Self.exportedFunction(named: "cursorDown", from: exportsValue, in: engine)
        let cursorUpFn = Self.exportedFunction(named: "cursorUp", from: exportsValue, in: engine)
        let cursorClickFn = Self.exportedFunction(named: "cursorClick", from: exportsValue, in: engine)
        let cursorEnterFn = Self.exportedFunction(named: "cursorEnter", from: exportsValue, in: engine)
        let cursorLeaveFn = Self.exportedFunction(named: "cursorLeave", from: exportsValue, in: engine)
        let mediaStatusChangedFn = Self.exportedFunction(named: "mediaStatusChanged", from: exportsValue, in: engine)
        let mediaPropertiesChangedFn = Self.exportedFunction(named: "mediaPropertiesChanged", from: exportsValue, in: engine)
        let mediaThumbnailChangedFn = Self.exportedFunction(named: "mediaThumbnailChanged", from: exportsValue, in: engine)

        self.id = id
        self.engine = engine
        self.boundLayer = layer
        self.layerID = layer?.id
        if let rawWorkshop = exportsValue?.forProperty("__workshopId"), !rawWorkshop.isUndefined, !rawWorkshop.isNull {
            let text = rawWorkshop.toString()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.workshopID = text.isEmpty ? workshopIDHint : text
        } else {
            self.workshopID = workshopIDHint
        }
        self.fallbackLayerName = layer?.name
        self.exportsValue = exportsValue
        self.lastCapturedError = initialError
        self.updateFn = updateFn
        self.initFn = initFn
        self.applyUserPropertiesFn = applyUserPropertiesFn
        self.cursorMoveFn = cursorMoveFn
        self.cursorDownFn = cursorDownFn
        self.cursorUpFn = cursorUpFn
        self.cursorClickFn = cursorClickFn
        self.cursorEnterFn = cursorEnterFn
        self.cursorLeaveFn = cursorLeaveFn
        self.mediaStatusChangedFn = mediaStatusChangedFn
        self.mediaPropertiesChangedFn = mediaPropertiesChangedFn
        self.mediaThumbnailChangedFn = mediaThumbnailChangedFn
        self.hasInit = initFn != nil
        self.hasUpdate = updateFn != nil
        self.hasCursorMoveHandler = cursorMoveFn != nil
        self.hasCursorDownHandler = cursorDownFn != nil
        self.hasCursorUpHandler = cursorUpFn != nil
        self.hasCursorClickHandler = cursorClickFn != nil
        self.hasCursorEnterHandler = cursorEnterFn != nil
        self.hasCursorLeaveHandler = cursorLeaveFn != nil
        self.hasCursorEventHandlers = cursorMoveFn != nil
            || cursorDownFn != nil
            || cursorUpFn != nil
            || cursorClickFn != nil
            || cursorEnterFn != nil
            || cursorLeaveFn != nil
        self.hasMediaStatusChangedHandler = mediaStatusChangedFn != nil
        self.hasMediaPropertiesChangedHandler = mediaPropertiesChangedFn != nil
        self.hasMediaThumbnailChangedHandler = mediaThumbnailChangedFn != nil
    }

    public var isValid: Bool {
        guard let engine else { return false }
        return engine.withLock {
            exportsValue != nil && lastCapturedError == nil
        }
    }

    public var lastError: String? {
        guard let engine else { return lastCapturedError }
        return engine.withLock { lastCapturedError }
    }

    public var scriptProperties: [String: ScriptValue] {
        guard let engine else { return [:] }
        return engine.withLock {
            guard let exportsValue,
                  let propVal = exportsValue.forProperty("scriptProperties"),
                  !propVal.isUndefined,
                  !propVal.isNull else {
                return [:]
            }
            if case .object(let dict) = ScriptValueBridge.scriptValue(from: propVal, in: engine.context) {
                return dict
            }
            return [:]
        }
    }

    public func setScriptProperty(_ name: String, value: ScriptValue) {
        guard let engine else { return }
        engine.withLock {
            guard let exportsValue,
                  let propVal = exportsValue.forProperty("scriptProperties"),
                  !propVal.isUndefined,
                  !propVal.isNull else {
                return
            }
            propVal.setObject(
                ScriptValueBridge.jsValue(from: value, in: engine.context),
                forKeyedSubscript: name as NSString
            )
        }
    }

    public func hasExportedFunction(_ name: String) -> Bool {
        switch name {
        case "init": return hasInit
        case "update": return hasUpdate
        case "applyUserProperties": return applyUserPropertiesFn != nil
        case "cursorMove": return hasCursorMoveHandler
        case "cursorDown": return hasCursorDownHandler
        case "cursorUp": return hasCursorUpHandler
        case "cursorClick": return hasCursorClickHandler
        case "cursorEnter": return hasCursorEnterHandler
        case "cursorLeave": return hasCursorLeaveHandler
        case "mediaStatusChanged": return hasMediaStatusChangedHandler
        case "mediaPropertiesChanged": return hasMediaPropertiesChangedHandler
        case "mediaThumbnailChanged": return hasMediaThumbnailChangedHandler
        default:
            guard let engine else { return false }
            return engine.withLock {
                resolveFunction(name, in: engine) != nil
            }
        }
    }

    @discardableResult
    public func evaluateInit(_ initialValue: ScriptValue = .null) -> ScriptValue {
        guard hasInit else { return initialValue }
        return invokeValueTransform(function: initFn, functionName: "init", argument: initialValue) ?? initialValue
    }

    @discardableResult
    public func evaluateUpdate(_ currentValue: ScriptValue = .null) -> ScriptValue {
        guard hasUpdate else { return currentValue }
        return invokeValueTransform(function: updateFn, functionName: "update", argument: currentValue) ?? currentValue
    }

    /// Evaluates `init(value)` and returns `nil` if the function returned `undefined` (for example,
    /// when mutating `thisLayer` properties directly rather than returning a transformed value).
    public func evaluateInitIfReturned(_ initialValue: ScriptValue = .null) -> ScriptValue? {
        guard hasInit else { return nil }
        return invokeValueTransform(function: initFn, functionName: "init", argument: initialValue)
    }

    /// Evaluates `update(value)` and returns `nil` if the function returned `undefined` (for example,
    /// clock/date scripts that assign `thisLayer.text = ...` directly without returning a value).
    public func evaluateUpdateIfReturned(_ currentValue: ScriptValue = .null) -> ScriptValue? {
        guard hasUpdate else { return nil }
        return invokeValueTransform(function: updateFn, functionName: "update", argument: currentValue)
    }

    public func applyUserProperties(_ changedProperties: [String: ScriptValue]) {
        guard let applyUserPropertiesFn, let engine else { return }
        engine.withLock {
            let jsArg = ScriptValueBridge.jsValue(from: .object(changedProperties), in: engine.context)
            _ = callSafely(applyUserPropertiesFn, arguments: [jsArg], functionName: "applyUserProperties", in: engine)
        }
    }

    public func cursorMove(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(function: cursorMoveFn, functionName: "cursorMove", event: event)
    }

    public func cursorDown(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(function: cursorDownFn, functionName: "cursorDown", event: event)
    }

    public func cursorUp(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(function: cursorUpFn, functionName: "cursorUp", event: event)
    }

    public func cursorClick(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(function: cursorClickFn, functionName: "cursorClick", event: event)
    }

    public func cursorEnter(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(function: cursorEnterFn, functionName: "cursorEnter", event: event)
    }

    public func cursorLeave(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(function: cursorLeaveFn, functionName: "cursorLeave", event: event)
    }

    public func mediaStatusChanged(_ event: ScriptMediaStatusEvent) {
        guard let mediaStatusChangedFn, let engine else { return }
        engine.withLock {
            let obj = JSValue(newObjectIn: engine.context)!
            obj.setObject(event.enabled, forKeyedSubscript: "enabled" as NSString)
            obj.setObject(event.state.rawValue, forKeyedSubscript: "state" as NSString)
            _ = callSafely(mediaStatusChangedFn, arguments: [obj], functionName: "mediaStatusChanged", in: engine)
        }
    }

    public func mediaPropertiesChanged(_ event: ScriptMediaPropertiesEvent) {
        guard let mediaPropertiesChangedFn, let engine else { return }
        engine.withLock {
            let obj = JSValue(newObjectIn: engine.context)!
            obj.setObject(event.title, forKeyedSubscript: "title" as NSString)
            obj.setObject(event.artist, forKeyedSubscript: "artist" as NSString)
            obj.setObject(event.subTitle, forKeyedSubscript: "subTitle" as NSString)
            obj.setObject(event.albumTitle, forKeyedSubscript: "albumTitle" as NSString)
            obj.setObject(event.albumArtist, forKeyedSubscript: "albumArtist" as NSString)
            obj.setObject(event.genres, forKeyedSubscript: "genres" as NSString)
            obj.setObject(event.contentType, forKeyedSubscript: "contentType" as NSString)
            _ = callSafely(mediaPropertiesChangedFn, arguments: [obj], functionName: "mediaPropertiesChanged", in: engine)
        }
    }

    public func mediaThumbnailChanged(_ event: ScriptMediaThumbnailEvent) {
        guard let mediaThumbnailChangedFn, let engine else { return }
        engine.withLock {
            let ctx = engine.context
            let obj = JSValue(newObjectIn: ctx)!
            obj.setObject(event.hasThumbnail, forKeyedSubscript: "hasThumbnail" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.primaryColor, in: ctx), forKeyedSubscript: "primaryColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.secondaryColor, in: ctx), forKeyedSubscript: "secondaryColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.tertiaryColor, in: ctx), forKeyedSubscript: "tertiaryColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.textColor, in: ctx), forKeyedSubscript: "textColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.highContrastColor, in: ctx), forKeyedSubscript: "highContrastColor" as NSString)
            _ = callSafely(mediaThumbnailChangedFn, arguments: [obj], functionName: "mediaThumbnailChanged", in: engine)
        }
    }

    @discardableResult
    public func callFunction(_ name: String, arguments: [ScriptValue] = []) -> ScriptValue {
        guard let engine else { return .null }
        return engine.withLock {
            guard let fn = resolveFunction(name, in: engine) else { return .null }
            let jsArgs = arguments.map { ScriptValueBridge.jsValue(from: $0, in: engine.context) }
            guard let result = callSafely(fn, arguments: jsArgs, functionName: name, in: engine) else {
                return .null
            }
            return ScriptValueBridge.scriptValue(from: result, in: engine.context)
        }
    }

    // MARK: - Private helpers (must be called under engine lock unless otherwise noted)

    private var functionCache: [String: JSValue?] = [:]

    private static func exportedFunction(named name: String, from exportsValue: JSValue?, in engine: SceneScriptEngine) -> JSValue? {
        guard let exportsValue,
              let fn = exportsValue.forProperty(name),
              !fn.isUndefined,
              !fn.isNull,
              engine.isJSFunction(fn) else {
            return nil
        }
        return fn
    }

    private func resolveFunction(_ name: String, in engine: SceneScriptEngine) -> JSValue? {
        switch name {
        case "init": return initFn
        case "update": return updateFn
        case "applyUserProperties": return applyUserPropertiesFn
        case "cursorMove": return cursorMoveFn
        case "cursorDown": return cursorDownFn
        case "cursorUp": return cursorUpFn
        case "cursorClick": return cursorClickFn
        case "cursorEnter": return cursorEnterFn
        case "cursorLeave": return cursorLeaveFn
        case "mediaStatusChanged": return mediaStatusChangedFn
        case "mediaPropertiesChanged": return mediaPropertiesChangedFn
        case "mediaThumbnailChanged": return mediaThumbnailChangedFn
        default: break
        }
        if let cached = functionCache[name] {
            return cached
        }
        let fn = Self.exportedFunction(named: name, from: exportsValue, in: engine)
        functionCache[name] = fn
        return fn
    }

    private func invokeValueTransform(function: JSValue?, functionName: String, argument: ScriptValue) -> ScriptValue? {
        guard let function, let engine else { return nil }
        return engine.withLock {
            let jsArg = ScriptValueBridge.jsValue(from: argument, in: engine.context)
            guard let result = callSafely(function, arguments: [jsArg], functionName: functionName, in: engine) else {
                return nil
            }
            if result.isUndefined {
                return nil
            }
            return ScriptValueBridge.scriptValue(from: result, in: engine.context)
        }
    }

    private func dispatchCursorEvent(function: JSValue?, functionName: String, event: ScriptCursorEvent) {
        guard let function, let engine else { return }
        engine.withLock {
            let ctx = engine.context
            let obj = JSValue(newObjectIn: ctx)!
            obj.setObject(ScriptValueBridge.jsVec3(event.worldPosition, in: ctx), forKeyedSubscript: "worldPosition" as NSString)
            obj.setObject(ScriptValueBridge.jsVec2(event.screenPosition, in: ctx), forKeyedSubscript: "screenPosition" as NSString)
            obj.setObject(event.button, forKeyedSubscript: "button" as NSString)
            _ = callSafely(function, arguments: [obj], functionName: functionName, in: engine)
        }
    }

    private func callSafely(_ fn: JSValue, arguments: [Any], functionName: String, in engine: SceneScriptEngine) -> JSValue? {
        let previousWorkshopID = engine.activeWorkshopID
        engine.activeWorkshopID = workshopID
        defer { engine.activeWorkshopID = previousWorkshopID }
        engine.context.exception = nil
        let result = fn.call(withArguments: arguments)
        if let err = engine.consumeException(scriptID: id, contextLabel: functionName) {
            lastCapturedError = err
            return nil
        }
        return result
    }
}
