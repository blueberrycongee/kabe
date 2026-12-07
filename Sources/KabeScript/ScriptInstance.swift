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
                    // Comment out ES `import ...` statements cleanly (not dynamic `import(`)
                    let afterImport = skipWhitespaceAndComments(in: chars, from: i + 6)
                    if afterImport < count, chars[afterImport] != "(" {
                        output.append("/* ")
                        while i < count, chars[i] != ";", chars[i] != "\n" {
                            output.unicodeScalars.append(chars[i])
                            i += 1
                        }
                        if i < count, chars[i] == ";" {
                            output.append("; */")
                            i += 1
                        } else {
                            output.append(" */")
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

        return PreprocessedScript(wrappedSource: wrapped, exportedBindings: exports)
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
        layer: (any ScriptLayerProxy)? = nil
    ) {
        self.id = id
        self.engine = engine
        self.boundLayer = layer
        self.layerID = layer?.id
        self.fallbackLayerName = layer?.name
        self.exportsValue = exportsValue
        self.lastCapturedError = initialError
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

    public var hasInit: Bool {
        hasExportedFunction("init")
    }

    public var hasUpdate: Bool {
        hasExportedFunction("update")
    }

    public var hasCursorEventHandlers: Bool {
        hasExportedFunction("cursorEnter")
            || hasExportedFunction("cursorLeave")
            || hasExportedFunction("cursorDown")
            || hasExportedFunction("cursorUp")
            || hasExportedFunction("cursorClick")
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

    public func hasExportedFunction(_ name: String) -> Bool {
        guard let engine else { return false }
        return engine.withLock {
            guard let exportsValue,
                  let fn = exportsValue.forProperty(name),
                  !fn.isUndefined,
                  !fn.isNull else {
                return false
            }
            return engine.isJSFunction(fn)
        }
    }

    @discardableResult
    public func evaluateInit(_ initialValue: ScriptValue = .null) -> ScriptValue {
        invokeValueTransform(functionName: "init", argument: initialValue) ?? initialValue
    }

    @discardableResult
    public func evaluateUpdate(_ currentValue: ScriptValue = .null) -> ScriptValue {
        invokeValueTransform(functionName: "update", argument: currentValue) ?? currentValue
    }

    /// Evaluates `init(value)` and returns `nil` if the function returned `undefined` (for example,
    /// when mutating `thisLayer` properties directly rather than returning a transformed value).
    public func evaluateInitIfReturned(_ initialValue: ScriptValue = .null) -> ScriptValue? {
        invokeValueTransform(functionName: "init", argument: initialValue)
    }

    /// Evaluates `update(value)` and returns `nil` if the function returned `undefined` (for example,
    /// clock/date scripts that assign `thisLayer.text = ...` directly without returning a value).
    public func evaluateUpdateIfReturned(_ currentValue: ScriptValue = .null) -> ScriptValue? {
        invokeValueTransform(functionName: "update", argument: currentValue)
    }

    public func applyUserProperties(_ changedProperties: [String: ScriptValue]) {
        guard let engine else { return }
        engine.withLock {
            guard let fn = resolveFunction("applyUserProperties", in: engine) else { return }
            let jsArg = ScriptValueBridge.jsValue(from: .object(changedProperties), in: engine.context)
            _ = callSafely(fn, arguments: [jsArg], functionName: "applyUserProperties", in: engine)
        }
    }

    public func cursorMove(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(functionName: "cursorMove", event: event)
    }

    public func cursorDown(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(functionName: "cursorDown", event: event)
    }

    public func cursorUp(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(functionName: "cursorUp", event: event)
    }

    public func cursorClick(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(functionName: "cursorClick", event: event)
    }

    public func cursorEnter(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(functionName: "cursorEnter", event: event)
    }

    public func cursorLeave(_ event: ScriptCursorEvent) {
        dispatchCursorEvent(functionName: "cursorLeave", event: event)
    }

    public func mediaStatusChanged(_ event: ScriptMediaStatusEvent) {
        guard let engine else { return }
        engine.withLock {
            guard let fn = resolveFunction("mediaStatusChanged", in: engine) else { return }
            let obj = JSValue(newObjectIn: engine.context)!
            obj.setObject(event.enabled, forKeyedSubscript: "enabled" as NSString)
            obj.setObject(event.state.rawValue, forKeyedSubscript: "state" as NSString)
            _ = callSafely(fn, arguments: [obj], functionName: "mediaStatusChanged", in: engine)
        }
    }

    public func mediaPropertiesChanged(_ event: ScriptMediaPropertiesEvent) {
        guard let engine else { return }
        engine.withLock {
            guard let fn = resolveFunction("mediaPropertiesChanged", in: engine) else { return }
            let obj = JSValue(newObjectIn: engine.context)!
            obj.setObject(event.title, forKeyedSubscript: "title" as NSString)
            obj.setObject(event.artist, forKeyedSubscript: "artist" as NSString)
            obj.setObject(event.subTitle, forKeyedSubscript: "subTitle" as NSString)
            obj.setObject(event.albumTitle, forKeyedSubscript: "albumTitle" as NSString)
            obj.setObject(event.albumArtist, forKeyedSubscript: "albumArtist" as NSString)
            obj.setObject(event.genres, forKeyedSubscript: "genres" as NSString)
            obj.setObject(event.contentType, forKeyedSubscript: "contentType" as NSString)
            _ = callSafely(fn, arguments: [obj], functionName: "mediaPropertiesChanged", in: engine)
        }
    }

    public func mediaThumbnailChanged(_ event: ScriptMediaThumbnailEvent) {
        guard let engine else { return }
        engine.withLock {
            guard let fn = resolveFunction("mediaThumbnailChanged", in: engine) else { return }
            let ctx = engine.context
            let obj = JSValue(newObjectIn: ctx)!
            obj.setObject(event.hasThumbnail, forKeyedSubscript: "hasThumbnail" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.primaryColor, in: ctx), forKeyedSubscript: "primaryColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.secondaryColor, in: ctx), forKeyedSubscript: "secondaryColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.tertiaryColor, in: ctx), forKeyedSubscript: "tertiaryColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.textColor, in: ctx), forKeyedSubscript: "textColor" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(event.highContrastColor, in: ctx), forKeyedSubscript: "highContrastColor" as NSString)
            _ = callSafely(fn, arguments: [obj], functionName: "mediaThumbnailChanged", in: engine)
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

    // MARK: - Private helpers (must be called under engine lock)

    private var functionCache: [String: JSValue?] = [:]

    private func resolveFunction(_ name: String, in engine: SceneScriptEngine) -> JSValue? {
        if let cached = functionCache[name] {
            return cached
        }
        guard let exportsValue,
              let fn = exportsValue.forProperty(name),
              !fn.isUndefined,
              !fn.isNull,
              engine.isJSFunction(fn) else {
            functionCache[name] = .some(nil)
            return nil
        }
        functionCache[name] = fn
        return fn
    }

    private func invokeValueTransform(functionName: String, argument: ScriptValue) -> ScriptValue? {
        guard let engine else { return nil }
        return engine.withLock {
            guard let fn = resolveFunction(functionName, in: engine) else {
                return nil
            }
            let jsArg = ScriptValueBridge.jsValue(from: argument, in: engine.context)
            guard let result = callSafely(fn, arguments: [jsArg], functionName: functionName, in: engine) else {
                return nil
            }
            if result.isUndefined {
                return nil
            }
            return ScriptValueBridge.scriptValue(from: result, in: engine.context)
        }
    }

    private func dispatchCursorEvent(functionName: String, event: ScriptCursorEvent) {
        guard let engine else { return }
        engine.withLock {
            guard let fn = resolveFunction(functionName, in: engine) else { return }
            let ctx = engine.context
            let obj = JSValue(newObjectIn: ctx)!
            obj.setObject(ScriptValueBridge.jsVec3(event.worldPosition, in: ctx), forKeyedSubscript: "worldPosition" as NSString)
            obj.setObject(ScriptValueBridge.jsVec2(event.screenPosition, in: ctx), forKeyedSubscript: "screenPosition" as NSString)
            obj.setObject(event.button, forKeyedSubscript: "button" as NSString)
            _ = callSafely(fn, arguments: [obj], functionName: functionName, in: engine)
        }
    }

    private func callSafely(_ fn: JSValue, arguments: [Any], functionName: String, in engine: SceneScriptEngine) -> JSValue? {
        engine.context.exception = nil
        let result = fn.call(withArguments: arguments)
        if let err = engine.consumeException(scriptID: id, contextLabel: functionName) {
            lastCapturedError = err
            return nil
        }
        return result
    }
}
