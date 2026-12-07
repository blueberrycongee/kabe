import Foundation
@preconcurrency import JavaScriptCore
import KabeCore
import simd

/// Configuration options for `SceneScriptEngine`.
public struct SceneScriptEngineConfiguration: Sendable {
    public var screenResolution: SIMD2<Double>
    public var canvasSize: SIMD2<Double>
    public var isWallpaper: Bool
    public var isDesktopDevice: Bool
    public var isRunningInEditor: Bool
    public var localStorageBackend: (any ScriptLocalStorageBackend)?
    public var logHandler: (@Sendable (ScriptLogMessage) -> Void)?

    public init(
        screenResolution: SIMD2<Double> = SIMD2<Double>(1920, 1080),
        canvasSize: SIMD2<Double> = SIMD2<Double>(1920, 1080),
        isWallpaper: Bool = true,
        isDesktopDevice: Bool = true,
        isRunningInEditor: Bool = false,
        localStorageBackend: (any ScriptLocalStorageBackend)? = nil,
        logHandler: (@Sendable (ScriptLogMessage) -> Void)? = nil
    ) {
        self.screenResolution = screenResolution
        self.canvasSize = canvasSize
        self.isWallpaper = isWallpaper
        self.isDesktopDevice = isDesktopDevice
        self.isRunningInEditor = isRunningInEditor
        self.localStorageBackend = localStorageBackend
        self.logHandler = logHandler
    }
}

/// Deterministic JavaScriptCore runtime implementing Wallpaper Engine SceneScript.
public final class SceneScriptEngine: @unchecked Sendable {
    private struct ScheduledTimer {
        let id: Int
        let callback: JSValue
        var fireTimeMs: Double
        let intervalMs: Double?
    }

    private let lock = NSRecursiveLock()
    internal let virtualMachine: JSVirtualMachine
    internal let context: JSContext

    private weak var host: (any SceneScriptHost)?
    private var configuration: SceneScriptEngineConfiguration
    private var fallbackSceneState = ScriptSceneState.default
    private var overrideInputState: ScriptInputState?

    private var frametimeSeconds: Double = 0
    private var runtimeSeconds: Double = 0
    private var userProperties: [String: ScriptValue] = [:]
    private var userPropertiesJSObject: JSValue
    private var latestAudioSnapshot: AudioSpectrumSnapshot = .silent

    private var memoryGlobalStorage: [String: ScriptValue] = [:]
    private var memoryScreenStorage: [String: ScriptValue] = [:]

    private var nextTimerID: Int = 1
    private var timers: [Int: ScheduledTimer] = [:]

    private var nextHandleID: Int = 1
    private var layerHandles: [Int: any ScriptLayerProxy] = [:]
    private var layerIDMap: [ObjectIdentifier: Int] = [:]
    private var effectHandles: [Int: any ScriptEffectProxy] = [:]
    private var effectIDMap: [ObjectIdentifier: Int] = [:]
    private var animationHandles: [Int: any ScriptAnimationProxy] = [:]
    private var animationIDMap: [ObjectIdentifier: Int] = [:]

    private var activeInstances: [String: ScriptInstance] = [:]
    private var activeInstanceOrder: [String] = []
    private var capturedLogs: [ScriptLogMessage] = []

    public init(
        host: (any SceneScriptHost)? = nil,
        configuration: SceneScriptEngineConfiguration = .init()
    ) {
        self.host = host
        self.configuration = configuration
        self.virtualMachine = JSVirtualMachine()
        guard let ctx = JSContext(virtualMachine: virtualMachine) else {
            fatalError("Failed to initialize JavaScriptCore JSContext")
        }
        self.context = ctx
        self.userPropertiesJSObject = JSValue(newObjectIn: ctx)!

        installExceptionHandler()
        installNativeBridge()
        ctx.evaluateScript(SceneScriptStdlib.coreJavaScript, withSourceURL: URL(string: "kabe://stdlib/scenescript.js"))
        _ = consumeException(scriptID: "__stdlib__", contextLabel: "init")

        if let host {
            for (k, v) in host.userPropertiesSnapshot() {
                let sv = ScriptValue(v)
                userProperties[k] = sv
                userPropertiesJSObject.setObject(
                    ScriptValueBridge.jsValue(from: sv, in: ctx),
                    forKeyedSubscript: k as NSString
                )
            }
        }
    }

    // MARK: - Public State & Accessors

    public var runtime: Double {
        withLock { runtimeSeconds }
    }

    public var frametime: Double {
        withLock { frametimeSeconds }
    }

    public var logs: [ScriptLogMessage] {
        withLock { capturedLogs }
    }

    public func clearLogs() {
        withLock { capturedLogs.removeAll() }
    }

    public func setScreenResolution(_ resolution: SIMD2<Double>, canvasSize: SIMD2<Double>? = nil) {
        withLock {
            configuration.screenResolution = resolution
            if let canvasSize {
                configuration.canvasSize = canvasSize
            }
        }
    }

    public func setInputState(_ inputState: ScriptInputState?) {
        withLock {
            overrideInputState = inputState
        }
    }

    // MARK: - Script Loading & Evaluation

    public func loadScript(
        _ source: String,
        id: String = UUID().uuidString,
        layer: (any ScriptLayerProxy)? = nil,
        effect: (any ScriptEffectProxy)? = nil,
        objectTarget: ScriptObjectTarget = .automatic,
        scriptPropertyOverrides: [String: ScriptValue] = [:]
    ) -> ScriptInstance {
        withLock {
            let preprocessed = SceneScriptPreprocessor.preprocess(source)
            context.exception = nil
            let factory = context.evaluateScript(
                preprocessed.wrappedSource,
                withSourceURL: URL(string: "kabe://scripts/\(id).js")
            )
            if let compileError = consumeException(scriptID: id, contextLabel: "compile") {
                let instance = ScriptInstance(id: id, engine: self, exportsValue: nil, initialError: compileError, layer: layer)
                registerActiveInstance(instance)
                return instance
            }

            guard let factory, !factory.isUndefined, !factory.isNull else {
                let err = "Failed to compile SceneScript factory for '\(id)'"
                appendLog(level: .error, message: err, scriptID: id)
                let instance = ScriptInstance(id: id, engine: self, exportsValue: nil, initialError: err, layer: layer)
                registerActiveInstance(instance)
                return instance
            }

            let jsLayer = wrapLayerIfPresent(layer)
            let jsEffect = wrapEffectIfPresent(effect)
            let jsScene = context.objectForKeyedSubscript("thisScene") ?? JSValue(nullIn: context)!
            let jsObject = resolveThisObject(
                target: objectTarget,
                layer: jsLayer,
                effect: jsEffect,
                scene: jsScene
            )
            let jsCreateScriptProperties = makeCreateScriptPropertiesFunction(overrides: scriptPropertyOverrides)

            let exports = factory.call(withArguments: [
                jsLayer,
                jsObject,
                jsEffect,
                jsScene,
                jsCreateScriptProperties,
            ])

            if let runtimeError = consumeException(scriptID: id, contextLabel: "load") {
                let instance = ScriptInstance(id: id, engine: self, exportsValue: nil, initialError: runtimeError, layer: layer)
                registerActiveInstance(instance)
                return instance
            }

            let instance = ScriptInstance(id: id, engine: self, exportsValue: exports, initialError: nil, layer: layer)
            registerActiveInstance(instance)
            return instance
        }
    }

    public func unloadScript(id: String) {
        withLock {
            _ = activeInstances.removeValue(forKey: id)
            activeInstanceOrder.removeAll { $0 == id }
        }
    }

    private func registerActiveInstance(_ instance: ScriptInstance) {
        if activeInstances[instance.id] == nil {
            activeInstanceOrder.append(instance.id)
        }
        activeInstances[instance.id] = instance
    }

    private var orderedInstances: [ScriptInstance] {
        activeInstanceOrder.compactMap { activeInstances[$0] }
    }

    public func script(withID id: String) -> ScriptInstance? {
        withLock { activeInstances[id] }
    }

    /// Evaluates an arbitrary JS expression in the engine's global context (e.g. for inspecting `shared` or `localStorage`).
    @discardableResult
    public func evaluateGlobal(_ source: String, scriptID: String = "__eval__") -> ScriptValue {
        withLock {
            context.exception = nil
            let res = context.evaluateScript(source, withSourceURL: URL(string: "kabe://eval/\(scriptID).js"))
            if consumeException(scriptID: scriptID, contextLabel: "eval") != nil {
                return .null
            }
            return ScriptValueBridge.scriptValue(from: res, in: context)
        }
    }

    // MARK: - Deterministic Frame Tick & Timers

    /// Advances `engine.frametime`, `engine.runtime`, and fires any due `setTimeout`/`setInterval` callbacks deterministically.
    public func tick(deltaTime: Double) {
        withLock {
            let dt = max(0.0, deltaTime)
            frametimeSeconds = dt
            runtimeSeconds += dt
            let targetMs = runtimeSeconds * 1000.0
            fireDueTimers(upToMs: targetMs)
        }
    }

    private func fireDueTimers(upToMs targetMs: Double) {
        let maxTotalFiresPerTick = 4096
        var firedCount = 0

        while firedCount < maxTotalFiresPerTick {
            var nextTimer: ScheduledTimer?
            for timer in timers.values where timer.fireTimeMs <= targetMs {
                if let currentBest = nextTimer {
                    if timer.fireTimeMs < currentBest.fireTimeMs ||
                        (timer.fireTimeMs == currentBest.fireTimeMs && timer.id < currentBest.id) {
                        nextTimer = timer
                    }
                } else {
                    nextTimer = timer
                }
            }

            guard let due = nextTimer else { break }
            firedCount += 1

            if let intervalMs = due.intervalMs {
                // Reschedule before calling in case callback clears itself; keep monotonic progress
                let step = max(1.0, intervalMs)
                if var existing = timers[due.id] {
                    existing.fireTimeMs += step
                    timers[due.id] = existing
                }
            } else {
                timers.removeValue(forKey: due.id)
            }

            context.exception = nil
            due.callback.call(withArguments: [])
            _ = consumeException(scriptID: "timer#\(due.id)", contextLabel: "timerCallback")
        }
    }

    // MARK: - User Properties, Audio & Events

    public func updateUserProperties(_ properties: [String: UserPropertyValue]) {
        let mapped = properties.mapValues { ScriptValue($0) }
        updateUserProperties(mapped)
    }

    public func updateUserProperties(_ properties: [String: ScriptValue]) {
        withLock {
            var changed: [String: ScriptValue] = [:]
            for (key, newValue) in properties {
                if userProperties[key] != newValue {
                    changed[key] = newValue
                }
                userProperties[key] = newValue
                userPropertiesJSObject.setObject(
                    ScriptValueBridge.jsValue(from: newValue, in: context),
                    forKeyedSubscript: key as NSString
                )
            }

            let notifyPayload = changed.isEmpty ? properties : changed
            for instance in orderedInstances {
                instance.applyUserProperties(notifyPayload)
            }
        }
    }

    public func updateAudioSpectrum(_ snapshot: AudioSpectrumSnapshot) {
        withLock {
            latestAudioSnapshot = snapshot
            guard let fn = context.objectForKeyedSubscript("__kabeUpdateAudioBuffers"),
                  !fn.isUndefined else {
                return
            }
            let l16 = snapshot.left16.map { Double($0) }
            let r16 = snapshot.right16.map { Double($0) }
            let l32 = snapshot.left32.map { Double($0) }
            let r32 = snapshot.right32.map { Double($0) }
            let l64 = snapshot.left64.map { Double($0) }
            let r64 = snapshot.right64.map { Double($0) }
            fn.call(withArguments: [l16, r16, l32, r32, l64, r64])
            _ = consumeException(scriptID: "__audio__", contextLabel: "updateAudioSpectrum")
        }
    }

    public func hasCursorHandlers(forLayerID layerID: Int) -> Bool {
        withLock {
            orderedInstances.contains { $0.layerID == layerID && $0.hasCursorEventHandlers }
        }
    }

    /// Fast check so render loops can skip hit-testing & cursor event allocation when no script listens to pointer input.
    public var hasAnyCursorListeners: Bool {
        withLock {
            orderedInstances.contains { $0.hasCursorEventHandlers }
        }
    }

    public func dispatchCursorMove(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances where instance.hasCursorEventHandlers {
                instance.cursorMove(event)
            }
        }
    }

    public func dispatchCursorMove(_ event: ScriptCursorEvent, layerID: Int) {
        withLock {
            for instance in orderedInstances where instance.layerID == layerID && instance.hasCursorEventHandlers {
                instance.cursorMove(event)
            }
        }
    }

    public func dispatchCursorMove(_ event: ScriptCursorEvent, layerName: String) {
        withLock {
            for instance in orderedInstances where instance.layerName == layerName {
                instance.cursorMove(event)
            }
        }
    }

    public func dispatchCursorDown(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances where instance.hasCursorEventHandlers {
                instance.cursorDown(event)
            }
        }
    }

    public func dispatchCursorDown(_ event: ScriptCursorEvent, layerID: Int) {
        withLock {
            for instance in orderedInstances where instance.layerID == layerID && instance.hasCursorEventHandlers {
                instance.cursorDown(event)
            }
        }
    }

    public func dispatchCursorDown(_ event: ScriptCursorEvent, layerName: String) {
        withLock {
            for instance in orderedInstances where instance.layerName == layerName {
                instance.cursorDown(event)
            }
        }
    }

    public func dispatchSceneCursorDown(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances where instance.layerID == nil && instance.hasCursorEventHandlers {
                instance.cursorDown(event)
            }
        }
    }

    public func dispatchCursorUp(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances where instance.hasCursorEventHandlers {
                instance.cursorUp(event)
            }
        }
    }

    public func dispatchCursorUp(_ event: ScriptCursorEvent, layerID: Int) {
        withLock {
            for instance in orderedInstances where instance.layerID == layerID && instance.hasCursorEventHandlers {
                instance.cursorUp(event)
            }
        }
    }

    public func dispatchCursorUp(_ event: ScriptCursorEvent, layerName: String) {
        withLock {
            for instance in orderedInstances where instance.layerName == layerName {
                instance.cursorUp(event)
            }
        }
    }

    public func dispatchSceneCursorUp(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances where instance.layerID == nil && instance.hasCursorEventHandlers {
                instance.cursorUp(event)
            }
        }
    }

    public func dispatchCursorClick(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances where instance.hasCursorEventHandlers {
                instance.cursorClick(event)
            }
        }
    }

    public func dispatchCursorClick(_ event: ScriptCursorEvent, layerID: Int) {
        withLock {
            for instance in orderedInstances where instance.layerID == layerID && instance.hasCursorEventHandlers {
                instance.cursorClick(event)
            }
        }
    }

    public func dispatchCursorClick(_ event: ScriptCursorEvent, layerName: String) {
        withLock {
            for instance in orderedInstances where instance.layerName == layerName {
                instance.cursorClick(event)
            }
        }
    }

    public func dispatchCursorEnter(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances {
                instance.cursorEnter(event)
            }
        }
    }

    public func dispatchCursorEnter(_ event: ScriptCursorEvent, layerID: Int) {
        withLock {
            for instance in orderedInstances where instance.layerID == layerID && instance.hasCursorEventHandlers {
                instance.cursorEnter(event)
            }
        }
    }

    public func dispatchCursorEnter(_ event: ScriptCursorEvent, layerName: String) {
        withLock {
            for instance in orderedInstances where instance.layerName == layerName {
                instance.cursorEnter(event)
            }
        }
    }

    public func dispatchCursorLeave(_ event: ScriptCursorEvent) {
        withLock {
            for instance in orderedInstances {
                instance.cursorLeave(event)
            }
        }
    }

    public func dispatchCursorLeave(_ event: ScriptCursorEvent, layerID: Int) {
        withLock {
            for instance in orderedInstances where instance.layerID == layerID && instance.hasCursorEventHandlers {
                instance.cursorLeave(event)
            }
        }
    }

    public func dispatchCursorLeave(_ event: ScriptCursorEvent, layerName: String) {
        withLock {
            for instance in orderedInstances where instance.layerName == layerName {
                instance.cursorLeave(event)
            }
        }
    }

    public func dispatchMediaStatusChanged(_ event: ScriptMediaStatusEvent) {
        withLock {
            for instance in orderedInstances {
                instance.mediaStatusChanged(event)
            }
        }
    }

    public func dispatchMediaPropertiesChanged(_ event: ScriptMediaPropertiesEvent) {
        withLock {
            for instance in orderedInstances {
                instance.mediaPropertiesChanged(event)
            }
        }
    }

    public func dispatchMediaThumbnailChanged(_ event: ScriptMediaThumbnailEvent) {
        withLock {
            for instance in orderedInstances {
                instance.mediaThumbnailChanged(event)
            }
        }
    }

    // MARK: - Internal Helpers

    @discardableResult
    internal func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    internal func isJSFunction(_ value: JSValue) -> Bool {
        guard !value.isUndefined, !value.isNull, let ctxRef = context.jsGlobalContextRef,
              let valRef = value.jsValueRef,
              let objRef = JSValueToObject(ctxRef, valRef, nil) else {
            return false
        }
        return JSObjectIsFunction(ctxRef, objRef)
    }

    internal func consumeException(scriptID: String?, contextLabel: String) -> String? {
        guard let exc = context.exception, !exc.isUndefined, !exc.isNull else {
            return nil
        }
        let message = exc.toString() ?? "Unknown JavaScript error"
        let line = exc.forProperty("line")?.toInt32() ?? 0
        let formatted = line > 0 ? "[\(contextLabel)] line \(line): \(message)" : "[\(contextLabel)] \(message)"
        context.exception = nil
        appendLog(level: .error, message: formatted, scriptID: scriptID)
        return formatted
    }

    private func installExceptionHandler() {
        context.exceptionHandler = { [weak self] ctx, exception in
            guard let self, let exception else { return }
            let message = exception.toString() ?? "Unknown JavaScript exception"
            let line = exception.forProperty("line")?.toInt32() ?? 0
            let formatted = line > 0 ? "line \(line): \(message)" : message
            ctx?.exception = exception
            self.appendLog(level: .error, message: formatted, scriptID: nil)
        }
    }

    private func appendLog(level: ScriptLogLevel, message: String, scriptID: String?) {
        let entry = ScriptLogMessage(
            level: level,
            message: message,
            scriptID: scriptID,
            timestamp: runtimeSeconds
        )
        capturedLogs.append(entry)
        configuration.logHandler?(entry)
    }

    private func currentSceneState() -> ScriptSceneState {
        host?.sceneState() ?? fallbackSceneState
    }

    private func saveSceneState(_ state: ScriptSceneState) {
        if let host {
            host.updateSceneState(state)
        } else {
            fallbackSceneState = state
        }
    }

    private func currentInputState() -> ScriptInputState {
        if let overrideInputState {
            return overrideInputState
        }
        return host?.inputState() ?? .zero
    }

    private func makeCreateScriptPropertiesFunction(overrides: [String: ScriptValue]) -> JSValue {
        guard let factory = context.objectForKeyedSubscript("__kabeMakeCreateScriptProperties"),
              !factory.isUndefined else {
            return context.objectForKeyedSubscript("createScriptProperties") ?? JSValue(undefinedIn: context)!
        }
        if overrides.isEmpty {
            return factory.call(withArguments: [JSValue(nullIn: context)!])!
        }
        let jsOverrides = ScriptValueBridge.jsValue(from: .object(overrides), in: context)
        return factory.call(withArguments: [jsOverrides])!
    }

    private func resolveThisObject(
        target: ScriptObjectTarget,
        layer: JSValue,
        effect: JSValue,
        scene: JSValue
    ) -> JSValue {
        switch target {
        case .automatic:
            if !effect.isNull && !effect.isUndefined { return effect }
            if !layer.isNull && !layer.isUndefined { return layer }
            return scene
        case .layer:
            return layer
        case .effect:
            return effect
        case .scene:
            return scene
        case .none:
            return JSValue(nullIn: context)!
        }
    }

    private func registerLayerHandle(_ layer: (any ScriptLayerProxy)?) -> Int {
        guard let layer else { return 0 }
        let oid = ObjectIdentifier(layer)
        if let existing = layerIDMap[oid] {
            return existing
        }
        let handle = nextHandleID
        nextHandleID += 1
        layerIDMap[oid] = handle
        layerHandles[handle] = layer
        return handle
    }

    private func registerEffectHandle(_ effect: (any ScriptEffectProxy)?) -> Int {
        guard let effect else { return 0 }
        let oid = ObjectIdentifier(effect)
        if let existing = effectIDMap[oid] {
            return existing
        }
        let handle = nextHandleID
        nextHandleID += 1
        effectIDMap[oid] = handle
        effectHandles[handle] = effect
        return handle
    }

    private func registerAnimationHandle(_ animation: (any ScriptAnimationProxy)?) -> Int {
        guard let animation else { return 0 }
        let oid = ObjectIdentifier(animation)
        if let existing = animationIDMap[oid] {
            return existing
        }
        let handle = nextHandleID
        nextHandleID += 1
        animationIDMap[oid] = handle
        animationHandles[handle] = animation
        return handle
    }

    private func wrapLayerIfPresent(_ layer: (any ScriptLayerProxy)?) -> JSValue {
        let handle = registerLayerHandle(layer)
        guard handle != 0,
              let wrapper = context.objectForKeyedSubscript("__kabeWrapLayer"),
              let wrapped = wrapper.call(withArguments: [handle]) else {
            return JSValue(nullIn: context)!
        }
        return wrapped
    }

    private func wrapEffectIfPresent(_ effect: (any ScriptEffectProxy)?) -> JSValue {
        let handle = registerEffectHandle(effect)
        guard handle != 0,
              let wrapper = context.objectForKeyedSubscript("__kabeWrapEffect"),
              let wrapped = wrapper.call(withArguments: [handle]) else {
            return JSValue(nullIn: context)!
        }
        return wrapped
    }

    // MARK: - Native Bridge Installation

    private func installNativeBridge() {
        let bridge = JSValue(newObjectIn: context)!

        installEngineAndInputBridge(into: bridge)
        installStorageAndConsoleBridge(into: bridge)
        installSceneBridge(into: bridge)
        installLayerBridge(into: bridge)
        installEffectAndAnimationBridge(into: bridge)

        context.setObject(bridge, forKeyedSubscript: "__kabeBridge" as NSString)
    }

    private func installEngineAndInputBridge(into bridge: JSValue) {
        let getFrametime: @convention(block) () -> Double = { [weak self] in
            self?.frametimeSeconds ?? 0
        }
        let getRuntime: @convention(block) () -> Double = { [weak self] in
            self?.runtimeSeconds ?? 0
        }
        let getScreenRes: @convention(block) () -> JSValue = { [weak self] in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec2(self.configuration.screenResolution, in: self.context)
        }
        let getCanvasSize: @convention(block) () -> JSValue = { [weak self] in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec2(self.configuration.canvasSize, in: self.context)
        }
        let getUserProps: @convention(block) () -> JSValue = { [weak self] in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return self.userPropertiesJSObject
        }
        let isWallpaper: @convention(block) () -> Bool = { [weak self] in
            self?.configuration.isWallpaper ?? true
        }
        let isDesktop: @convention(block) () -> Bool = { [weak self] in
            self?.configuration.isDesktopDevice ?? true
        }
        let isEditor: @convention(block) () -> Bool = { [weak self] in
            self?.configuration.isRunningInEditor ?? false
        }
        let syncAudioBuffer: @convention(block) (JSValue) -> Void = { [weak self] buf in
            guard let self else { return }
            let res = Int(buf.forProperty("resolution")?.toInt32() ?? 16)
            let snap = self.latestAudioSnapshot
            let srcL: [Float]
            let srcR: [Float]
            switch res {
            case 16: srcL = snap.left16; srcR = snap.right16
            case 32: srcL = snap.left32; srcR = snap.right32
            default: srcL = snap.left64; srcR = snap.right64
            }
            let leftArr = buf.forProperty("left")
            let rightArr = buf.forProperty("right")
            let avgArr = buf.forProperty("average")
            for i in 0..<res {
                let l = i < srcL.count ? Double(srcL[i]) : 0.0
                let r = i < srcR.count ? Double(srcR[i]) : 0.0
                leftArr?.setValue(l, at: i)
                rightArr?.setValue(r, at: i)
                avgArr?.setValue((l + r) * 0.5, at: i)
            }
        }
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] callback, delayMs in
            guard let self, self.isJSFunction(callback) else { return 0 }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let fireTime = self.runtimeSeconds * 1000.0 + max(0.0, delayMs)
            self.timers[id] = ScheduledTimer(id: id, callback: callback, fireTimeMs: fireTime, intervalMs: nil)
            return id
        }
        let setIntervalBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] callback, intervalMs in
            guard let self, self.isJSFunction(callback) else { return 0 }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let step = max(1.0, intervalMs)
            let fireTime = self.runtimeSeconds * 1000.0 + step
            self.timers[id] = ScheduledTimer(id: id, callback: callback, fireTimeMs: fireTime, intervalMs: step)
            return id
        }
        let clearTimerBlock: @convention(block) (Int) -> Void = { [weak self] timerId in
            self?.timers.removeValue(forKey: timerId)
        }

        let inputWorld: @convention(block) () -> JSValue = { [weak self] in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec3(self.currentInputState().cursorWorldPosition, in: self.context)
        }
        let inputScreen: @convention(block) () -> JSValue = { [weak self] in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec2(self.currentInputState().cursorScreenPosition, in: self.context)
        }
        let inputLeft: @convention(block) () -> Bool = { [weak self] in
            self?.currentInputState().cursorLeftDown ?? false
        }
        let inputRight: @convention(block) () -> Bool = { [weak self] in
            self?.currentInputState().cursorRightDown ?? false
        }
        let inputMiddle: @convention(block) () -> Bool = { [weak self] in
            self?.currentInputState().cursorMiddleDown ?? false
        }

        bridge.setObject(unsafeBitCast(getFrametime, to: AnyObject.self), forKeyedSubscript: "engineGetFrametime" as NSString)
        bridge.setObject(unsafeBitCast(getRuntime, to: AnyObject.self), forKeyedSubscript: "engineGetRuntime" as NSString)
        bridge.setObject(unsafeBitCast(getScreenRes, to: AnyObject.self), forKeyedSubscript: "engineGetScreenResolution" as NSString)
        bridge.setObject(unsafeBitCast(getCanvasSize, to: AnyObject.self), forKeyedSubscript: "engineGetCanvasSize" as NSString)
        bridge.setObject(unsafeBitCast(getUserProps, to: AnyObject.self), forKeyedSubscript: "engineGetUserProperties" as NSString)
        bridge.setObject(unsafeBitCast(isWallpaper, to: AnyObject.self), forKeyedSubscript: "engineIsWallpaper" as NSString)
        bridge.setObject(unsafeBitCast(isDesktop, to: AnyObject.self), forKeyedSubscript: "engineIsDesktopDevice" as NSString)
        bridge.setObject(unsafeBitCast(isEditor, to: AnyObject.self), forKeyedSubscript: "engineIsRunningInEditor" as NSString)
        bridge.setObject(unsafeBitCast(syncAudioBuffer, to: AnyObject.self), forKeyedSubscript: "syncAudioBuffer" as NSString)
        bridge.setObject(unsafeBitCast(setTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "setTimeout" as NSString)
        bridge.setObject(unsafeBitCast(setIntervalBlock, to: AnyObject.self), forKeyedSubscript: "setInterval" as NSString)
        bridge.setObject(unsafeBitCast(clearTimerBlock, to: AnyObject.self), forKeyedSubscript: "clearTimer" as NSString)
        bridge.setObject(unsafeBitCast(inputWorld, to: AnyObject.self), forKeyedSubscript: "inputGetWorldPosition" as NSString)
        bridge.setObject(unsafeBitCast(inputScreen, to: AnyObject.self), forKeyedSubscript: "inputGetScreenPosition" as NSString)
        bridge.setObject(unsafeBitCast(inputLeft, to: AnyObject.self), forKeyedSubscript: "inputGetLeftDown" as NSString)
        bridge.setObject(unsafeBitCast(inputRight, to: AnyObject.self), forKeyedSubscript: "inputGetRightDown" as NSString)
        bridge.setObject(unsafeBitCast(inputMiddle, to: AnyObject.self), forKeyedSubscript: "inputGetMiddleDown" as NSString)
    }

    private func installStorageAndConsoleBridge(into bridge: JSValue) {
        let storageGet: @convention(block) (String, Int) -> JSValue = { [weak self] key, rawLoc in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            let loc = ScriptStorageLocation(rawValue: rawLoc) ?? .global
            let val: ScriptValue?
            if let backend = self.configuration.localStorageBackend {
                val = backend.getValue(forKey: key, location: loc)
            } else {
                val = (loc == .global ? self.memoryGlobalStorage[key] : self.memoryScreenStorage[key])
            }
            guard let val else {
                return JSValue(undefinedIn: self.context)
            }
            return ScriptValueBridge.jsValue(from: val, in: self.context)
        }
        let storageSet: @convention(block) (String, JSValue, Int) -> Void = { [weak self] key, jsVal, rawLoc in
            guard let self else { return }
            let loc = ScriptStorageLocation(rawValue: rawLoc) ?? .global
            let sv = ScriptValueBridge.scriptValue(from: jsVal, in: self.context)
            if let backend = self.configuration.localStorageBackend {
                backend.setValue(sv, forKey: key, location: loc)
            } else if loc == .global {
                self.memoryGlobalStorage[key] = sv
            } else {
                self.memoryScreenStorage[key] = sv
            }
        }
        let storageDelete: @convention(block) (String, Int) -> Void = { [weak self] key, rawLoc in
            guard let self else { return }
            let loc = ScriptStorageLocation(rawValue: rawLoc) ?? .global
            if let backend = self.configuration.localStorageBackend {
                backend.removeValue(forKey: key, location: loc)
            } else if loc == .global {
                self.memoryGlobalStorage.removeValue(forKey: key)
            } else {
                self.memoryScreenStorage.removeValue(forKey: key)
            }
        }
        let storageClear: @convention(block) (Int) -> Void = { [weak self] rawLoc in
            guard let self else { return }
            let loc = ScriptStorageLocation(rawValue: rawLoc)
            if let backend = self.configuration.localStorageBackend {
                backend.clear(location: loc)
            } else {
                switch loc {
                case .global:
                    self.memoryGlobalStorage.removeAll()
                case .screen:
                    self.memoryScreenStorage.removeAll()
                case nil:
                    self.memoryGlobalStorage.removeAll()
                    self.memoryScreenStorage.removeAll()
                }
            }
        }
        let consoleLog: @convention(block) (String, String) -> Void = { [weak self] levelRaw, msg in
            guard let self else { return }
            let level = ScriptLogLevel(rawValue: levelRaw) ?? .info
            self.appendLog(level: level, message: msg, scriptID: nil)
        }

        bridge.setObject(unsafeBitCast(storageGet, to: AnyObject.self), forKeyedSubscript: "storageGet" as NSString)
        bridge.setObject(unsafeBitCast(storageSet, to: AnyObject.self), forKeyedSubscript: "storageSet" as NSString)
        bridge.setObject(unsafeBitCast(storageDelete, to: AnyObject.self), forKeyedSubscript: "storageDelete" as NSString)
        bridge.setObject(unsafeBitCast(storageClear, to: AnyObject.self), forKeyedSubscript: "storageClear" as NSString)
        bridge.setObject(unsafeBitCast(consoleLog, to: AnyObject.self), forKeyedSubscript: "consoleLog" as NSString)
    }

    private func installSceneBridge(into bridge: JSValue) {
        let sceneGetNumber: @convention(block) (String) -> Double = { [weak self] key in
            guard let self else { return 0 }
            let s = self.currentSceneState()
            switch key {
            case "fov": return s.fov
            case "nearz": return s.nearZ
            case "farz": return s.farZ
            case "bloomstrength": return s.bloomStrength
            case "bloomthreshold": return s.bloomThreshold
            case "camerashakeamplitude": return s.cameraShakeAmplitude
            case "camerashakespeed": return s.cameraShakeSpeed
            case "camerashakeroughness": return s.cameraShakeRoughness
            case "cameraparallaxamount": return s.cameraParallaxAmount
            case "cameraparallaxdelay": return s.cameraParallaxDelay
            case "cameraparallaxmouseinfluence": return s.cameraParallaxMouseInfluence
            default: return 0
            }
        }
        let sceneSetNumber: @convention(block) (String, Double) -> Void = { [weak self] key, val in
            guard let self else { return }
            var s = self.currentSceneState()
            switch key {
            case "fov": s.fov = val
            case "nearz": s.nearZ = val
            case "farz": s.farZ = val
            case "bloomstrength": s.bloomStrength = val
            case "bloomthreshold": s.bloomThreshold = val
            case "camerashakeamplitude": s.cameraShakeAmplitude = val
            case "camerashakespeed": s.cameraShakeSpeed = val
            case "camerashakeroughness": s.cameraShakeRoughness = val
            case "cameraparallaxamount": s.cameraParallaxAmount = val
            case "cameraparallaxdelay": s.cameraParallaxDelay = val
            case "cameraparallaxmouseinfluence": s.cameraParallaxMouseInfluence = val
            default: return
            }
            self.saveSceneState(s)
        }
        let sceneGetBool: @convention(block) (String) -> Bool = { [weak self] key in
            guard let self else { return false }
            let s = self.currentSceneState()
            switch key {
            case "clearenabled": return s.clearEnabled
            case "bloom": return s.bloom
            case "camerashake": return s.cameraShake
            case "cameraparallax": return s.cameraParallax
            case "ortho": return s.ortho
            default: return false
            }
        }
        let sceneSetBool: @convention(block) (String, Bool) -> Void = { [weak self] key, val in
            guard let self else { return }
            var s = self.currentSceneState()
            switch key {
            case "clearenabled": s.clearEnabled = val
            case "bloom": s.bloom = val
            case "camerashake": s.cameraShake = val
            case "cameraparallax": s.cameraParallax = val
            case "ortho": s.ortho = val
            default: return
            }
            self.saveSceneState(s)
        }
        let sceneGetVec3: @convention(block) (String) -> JSValue = { [weak self] key in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            let s = self.currentSceneState()
            let vec: SIMD3<Double>
            switch key {
            case "clearcolor": vec = s.clearColor
            case "ambientcolor": vec = s.ambientColor
            case "skylightcolor": vec = s.skylightColor
            default: vec = .zero
            }
            return ScriptValueBridge.jsVec3(vec, in: self.context)
        }
        let sceneSetVec3: @convention(block) (String, JSValue) -> Void = { [weak self] key, jsVal in
            guard let self else { return }
            var s = self.currentSceneState()
            let vec = ScriptValueBridge.simd3(from: jsVal)
            switch key {
            case "clearcolor": s.clearColor = vec
            case "ambientcolor": s.ambientColor = vec
            case "skylightcolor": s.skylightColor = vec
            default: return
            }
            self.saveSceneState(s)
        }
        let sceneGetLayerByName: @convention(block) (String) -> Int = { [weak self] name in
            guard let self else { return 0 }
            return self.registerLayerHandle(self.host?.layer(named: name))
        }
        let sceneGetLayerByIndex: @convention(block) (Int) -> Int = { [weak self] index in
            guard let self else { return 0 }
            return self.registerLayerHandle(self.host?.layer(at: index))
        }
        let sceneGetLayerCount: @convention(block) () -> Int = { [weak self] in
            self?.host?.layerCount ?? 0
        }
        let sceneCreateLayer: @convention(block) (String) -> Int = { [weak self] path in
            guard let self else { return 0 }
            return self.registerLayerHandle(self.host?.createLayer(path: path))
        }
        let sceneSortLayer: @convention(block) (Int, Int) -> Void = { [weak self] handle, index in
            guard let self, let layer = self.layerHandles[handle] else { return }
            self.host?.sortLayer(layer, index: index)
        }
        let sceneDestroyLayer: @convention(block) (Int) -> Void = { [weak self] handle in
            guard let self, let layer = self.layerHandles[handle] else { return }
            self.host?.destroyLayer(layer)
        }
        let sceneGetCameraTransforms: @convention(block) () -> JSValue = { [weak self] in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            let s = self.currentSceneState()
            let obj = JSValue(newObjectIn: self.context)!
            obj.setObject(ScriptValueBridge.jsVec3(s.cameraEye, in: self.context), forKeyedSubscript: "eye" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(s.cameraCenter, in: self.context), forKeyedSubscript: "center" as NSString)
            obj.setObject(ScriptValueBridge.jsVec3(s.cameraUp, in: self.context), forKeyedSubscript: "up" as NSString)
            return obj
        }
        let sceneSetCameraTransforms: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [weak self] eye, center, up in
            guard let self else { return }
            var s = self.currentSceneState()
            if !eye.isUndefined && !eye.isNull {
                s.cameraEye = ScriptValueBridge.simd3(from: eye, fallback: s.cameraEye)
            }
            if !center.isUndefined && !center.isNull {
                s.cameraCenter = ScriptValueBridge.simd3(from: center, fallback: s.cameraCenter)
            }
            if !up.isUndefined && !up.isNull {
                s.cameraUp = ScriptValueBridge.simd3(from: up, fallback: s.cameraUp)
            }
            self.saveSceneState(s)
        }

        bridge.setObject(unsafeBitCast(sceneGetNumber, to: AnyObject.self), forKeyedSubscript: "sceneGetNumber" as NSString)
        bridge.setObject(unsafeBitCast(sceneSetNumber, to: AnyObject.self), forKeyedSubscript: "sceneSetNumber" as NSString)
        bridge.setObject(unsafeBitCast(sceneGetBool, to: AnyObject.self), forKeyedSubscript: "sceneGetBool" as NSString)
        bridge.setObject(unsafeBitCast(sceneSetBool, to: AnyObject.self), forKeyedSubscript: "sceneSetBool" as NSString)
        bridge.setObject(unsafeBitCast(sceneGetVec3, to: AnyObject.self), forKeyedSubscript: "sceneGetVec3" as NSString)
        bridge.setObject(unsafeBitCast(sceneSetVec3, to: AnyObject.self), forKeyedSubscript: "sceneSetVec3" as NSString)
        bridge.setObject(unsafeBitCast(sceneGetLayerByName, to: AnyObject.self), forKeyedSubscript: "sceneGetLayerByName" as NSString)
        bridge.setObject(unsafeBitCast(sceneGetLayerByIndex, to: AnyObject.self), forKeyedSubscript: "sceneGetLayerByIndex" as NSString)
        bridge.setObject(unsafeBitCast(sceneGetLayerCount, to: AnyObject.self), forKeyedSubscript: "sceneGetLayerCount" as NSString)
        bridge.setObject(unsafeBitCast(sceneCreateLayer, to: AnyObject.self), forKeyedSubscript: "sceneCreateLayer" as NSString)
        bridge.setObject(unsafeBitCast(sceneSortLayer, to: AnyObject.self), forKeyedSubscript: "sceneSortLayer" as NSString)
        bridge.setObject(unsafeBitCast(sceneDestroyLayer, to: AnyObject.self), forKeyedSubscript: "sceneDestroyLayer" as NSString)
        bridge.setObject(unsafeBitCast(sceneGetCameraTransforms, to: AnyObject.self), forKeyedSubscript: "sceneGetCameraTransforms" as NSString)
        bridge.setObject(unsafeBitCast(sceneSetCameraTransforms, to: AnyObject.self), forKeyedSubscript: "sceneSetCameraTransforms" as NSString)
    }

    private func installLayerBridge(into bridge: JSValue) {
        let layerGetId: @convention(block) (Int) -> Int = { [weak self] h in
            self?.layerHandles[h]?.id ?? 0
        }
        let layerGetName: @convention(block) (Int) -> String = { [weak self] h in
            self?.layerHandles[h]?.name ?? ""
        }
        let layerGetOrigin: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec3(self.layerHandles[h]?.origin ?? .zero, in: self.context)
        }
        let layerSetOrigin: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.origin = ScriptValueBridge.simd3(from: v, fallback: layer.origin)
        }
        let layerGetScale: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec3(self.layerHandles[h]?.scale ?? SIMD3<Double>(1, 1, 1), in: self.context)
        }
        let layerSetScale: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.scale = ScriptValueBridge.simd3(from: v, fallback: layer.scale)
        }
        let layerGetAngles: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec3(self.layerHandles[h]?.angles ?? .zero, in: self.context)
        }
        let layerSetAngles: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.angles = ScriptValueBridge.simd3(from: v, fallback: layer.angles)
        }
        let layerGetSize: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec2(self.layerHandles[h]?.size ?? .zero, in: self.context)
        }
        let layerSetSize: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.size = ScriptValueBridge.simd2(from: v, fallback: layer.size)
        }
        let layerGetVisible: @convention(block) (Int) -> Bool = { [weak self] h in
            self?.layerHandles[h]?.visible ?? false
        }
        let layerSetVisible: @convention(block) (Int, Bool) -> Void = { [weak self] h, v in
            self?.layerHandles[h]?.visible = v
        }
        let layerGetAlpha: @convention(block) (Int) -> Double = { [weak self] h in
            self?.layerHandles[h]?.alpha ?? 1.0
        }
        let layerSetAlpha: @convention(block) (Int, Double) -> Void = { [weak self] h, v in
            self?.layerHandles[h]?.alpha = v
        }
        let layerGetColor: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec3(self.layerHandles[h]?.color ?? SIMD3<Double>(1, 1, 1), in: self.context)
        }
        let layerSetColor: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.color = ScriptValueBridge.simd3(from: v, fallback: layer.color)
        }
        let layerGetParallaxDepth: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(undefinedIn: JSContext.current())! }
            return ScriptValueBridge.jsVec2(self.layerHandles[h]?.parallaxDepth ?? SIMD2<Double>(1, 1), in: self.context)
        }
        let layerSetParallaxDepth: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.parallaxDepth = ScriptValueBridge.simd2(from: v, fallback: layer.parallaxDepth)
        }
        let layerGetText: @convention(block) (Int) -> JSValue = { [weak self] h in
            guard let self else { return JSValue(nullIn: JSContext.current())! }
            if let t = self.layerHandles[h]?.text {
                return JSValue(object: t, in: self.context)
            }
            return JSValue(nullIn: self.context)
        }
        let layerSetText: @convention(block) (Int, JSValue) -> Void = { [weak self] h, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            if v.isNull || v.isUndefined {
                layer.text = nil
            } else {
                layer.text = v.toString()
            }
        }
        let layerGetVolume: @convention(block) (Int) -> Double = { [weak self] h in
            self?.layerHandles[h]?.volume ?? 1.0
        }
        let layerSetVolume: @convention(block) (Int, Double) -> Void = { [weak self] h, v in
            self?.layerHandles[h]?.volume = v
        }
        let layerIsPlaying: @convention(block) (Int) -> Bool = { [weak self] h in
            self?.layerHandles[h]?.isPlaying ?? false
        }
        let layerPlay: @convention(block) (Int) -> Void = { [weak self] h in
            self?.layerHandles[h]?.play()
        }
        let layerPause: @convention(block) (Int) -> Void = { [weak self] h in
            self?.layerHandles[h]?.pause()
        }
        let layerStop: @convention(block) (Int) -> Void = { [weak self] h in
            self?.layerHandles[h]?.stop()
        }
        let layerGetParent: @convention(block) (Int) -> Int = { [weak self] h in
            guard let self else { return 0 }
            return self.registerLayerHandle(self.layerHandles[h]?.getParent())
        }
        let layerGetEffectByName: @convention(block) (Int, String) -> Int = { [weak self] h, name in
            guard let self else { return 0 }
            return self.registerEffectHandle(self.layerHandles[h]?.getEffect(named: name))
        }
        let layerGetEffectByIndex: @convention(block) (Int, Int) -> Int = { [weak self] h, idx in
            guard let self else { return 0 }
            return self.registerEffectHandle(self.layerHandles[h]?.getEffect(at: idx))
        }
        let layerGetEffectCount: @convention(block) (Int) -> Int = { [weak self] h in
            self?.layerHandles[h]?.effectCount ?? 0
        }
        let layerGetAnimationByName: @convention(block) (Int, String) -> Int = { [weak self] h, name in
            guard let self else { return 0 }
            return self.registerAnimationHandle(self.layerHandles[h]?.getAnimation(named: name))
        }
        let layerGetAnimationByIndex: @convention(block) (Int, Int) -> Int = { [weak self] h, idx in
            guard let self else { return 0 }
            return self.registerAnimationHandle(self.layerHandles[h]?.getAnimation(at: idx))
        }
        let layerGetAnimationCount: @convention(block) (Int) -> Int = { [weak self] h in
            self?.layerHandles[h]?.animationCount ?? 0
        }
        let layerGetTextureAnimation: @convention(block) (Int) -> Int = { [weak self] h in
            guard let self else { return 0 }
            return self.registerAnimationHandle(self.layerHandles[h]?.getTextureAnimation())
        }
        let layerGetProperty: @convention(block) (Int, String) -> JSValue = { [weak self] h, key in
            guard let self else { return JSValue(nullIn: JSContext.current())! }
            let val = self.layerHandles[h]?.getProperty(key) ?? .null
            return ScriptValueBridge.jsValue(from: val, in: self.context)
        }
        let layerSetProperty: @convention(block) (Int, String, JSValue) -> Void = { [weak self] h, key, v in
            guard let self, let layer = self.layerHandles[h] else { return }
            layer.setProperty(key, value: ScriptValueBridge.scriptValue(from: v, in: self.context))
        }

        bridge.setObject(unsafeBitCast(layerGetId, to: AnyObject.self), forKeyedSubscript: "layerGetId" as NSString)
        bridge.setObject(unsafeBitCast(layerGetName, to: AnyObject.self), forKeyedSubscript: "layerGetName" as NSString)
        bridge.setObject(unsafeBitCast(layerGetOrigin, to: AnyObject.self), forKeyedSubscript: "layerGetOrigin" as NSString)
        bridge.setObject(unsafeBitCast(layerSetOrigin, to: AnyObject.self), forKeyedSubscript: "layerSetOrigin" as NSString)
        bridge.setObject(unsafeBitCast(layerGetScale, to: AnyObject.self), forKeyedSubscript: "layerGetScale" as NSString)
        bridge.setObject(unsafeBitCast(layerSetScale, to: AnyObject.self), forKeyedSubscript: "layerSetScale" as NSString)
        bridge.setObject(unsafeBitCast(layerGetAngles, to: AnyObject.self), forKeyedSubscript: "layerGetAngles" as NSString)
        bridge.setObject(unsafeBitCast(layerSetAngles, to: AnyObject.self), forKeyedSubscript: "layerSetAngles" as NSString)
        bridge.setObject(unsafeBitCast(layerGetSize, to: AnyObject.self), forKeyedSubscript: "layerGetSize" as NSString)
        bridge.setObject(unsafeBitCast(layerSetSize, to: AnyObject.self), forKeyedSubscript: "layerSetSize" as NSString)
        bridge.setObject(unsafeBitCast(layerGetVisible, to: AnyObject.self), forKeyedSubscript: "layerGetVisible" as NSString)
        bridge.setObject(unsafeBitCast(layerSetVisible, to: AnyObject.self), forKeyedSubscript: "layerSetVisible" as NSString)
        bridge.setObject(unsafeBitCast(layerGetAlpha, to: AnyObject.self), forKeyedSubscript: "layerGetAlpha" as NSString)
        bridge.setObject(unsafeBitCast(layerSetAlpha, to: AnyObject.self), forKeyedSubscript: "layerSetAlpha" as NSString)
        bridge.setObject(unsafeBitCast(layerGetColor, to: AnyObject.self), forKeyedSubscript: "layerGetColor" as NSString)
        bridge.setObject(unsafeBitCast(layerSetColor, to: AnyObject.self), forKeyedSubscript: "layerSetColor" as NSString)
        bridge.setObject(unsafeBitCast(layerGetParallaxDepth, to: AnyObject.self), forKeyedSubscript: "layerGetParallaxDepth" as NSString)
        bridge.setObject(unsafeBitCast(layerSetParallaxDepth, to: AnyObject.self), forKeyedSubscript: "layerSetParallaxDepth" as NSString)
        bridge.setObject(unsafeBitCast(layerGetText, to: AnyObject.self), forKeyedSubscript: "layerGetText" as NSString)
        bridge.setObject(unsafeBitCast(layerSetText, to: AnyObject.self), forKeyedSubscript: "layerSetText" as NSString)
        bridge.setObject(unsafeBitCast(layerGetVolume, to: AnyObject.self), forKeyedSubscript: "layerGetVolume" as NSString)
        bridge.setObject(unsafeBitCast(layerSetVolume, to: AnyObject.self), forKeyedSubscript: "layerSetVolume" as NSString)
        bridge.setObject(unsafeBitCast(layerIsPlaying, to: AnyObject.self), forKeyedSubscript: "layerIsPlaying" as NSString)
        bridge.setObject(unsafeBitCast(layerPlay, to: AnyObject.self), forKeyedSubscript: "layerPlay" as NSString)
        bridge.setObject(unsafeBitCast(layerPause, to: AnyObject.self), forKeyedSubscript: "layerPause" as NSString)
        bridge.setObject(unsafeBitCast(layerStop, to: AnyObject.self), forKeyedSubscript: "layerStop" as NSString)
        bridge.setObject(unsafeBitCast(layerGetParent, to: AnyObject.self), forKeyedSubscript: "layerGetParent" as NSString)
        bridge.setObject(unsafeBitCast(layerGetEffectByName, to: AnyObject.self), forKeyedSubscript: "layerGetEffectByName" as NSString)
        bridge.setObject(unsafeBitCast(layerGetEffectByIndex, to: AnyObject.self), forKeyedSubscript: "layerGetEffectByIndex" as NSString)
        bridge.setObject(unsafeBitCast(layerGetEffectCount, to: AnyObject.self), forKeyedSubscript: "layerGetEffectCount" as NSString)
        bridge.setObject(unsafeBitCast(layerGetAnimationByName, to: AnyObject.self), forKeyedSubscript: "layerGetAnimationByName" as NSString)
        bridge.setObject(unsafeBitCast(layerGetAnimationByIndex, to: AnyObject.self), forKeyedSubscript: "layerGetAnimationByIndex" as NSString)
        bridge.setObject(unsafeBitCast(layerGetAnimationCount, to: AnyObject.self), forKeyedSubscript: "layerGetAnimationCount" as NSString)
        bridge.setObject(unsafeBitCast(layerGetTextureAnimation, to: AnyObject.self), forKeyedSubscript: "layerGetTextureAnimation" as NSString)
        bridge.setObject(unsafeBitCast(layerGetProperty, to: AnyObject.self), forKeyedSubscript: "layerGetProperty" as NSString)
        bridge.setObject(unsafeBitCast(layerSetProperty, to: AnyObject.self), forKeyedSubscript: "layerSetProperty" as NSString)
    }

    private func installEffectAndAnimationBridge(into bridge: JSValue) {
        let effectGetName: @convention(block) (Int) -> String = { [weak self] h in
            self?.effectHandles[h]?.name ?? ""
        }
        let effectGetVisible: @convention(block) (Int) -> Bool = { [weak self] h in
            self?.effectHandles[h]?.visible ?? false
        }
        let effectSetVisible: @convention(block) (Int, Bool) -> Void = { [weak self] h, v in
            self?.effectHandles[h]?.visible = v
        }
        let effectGetAlpha: @convention(block) (Int) -> Double = { [weak self] h in
            self?.effectHandles[h]?.alpha ?? 1.0
        }
        let effectSetAlpha: @convention(block) (Int, Double) -> Void = { [weak self] h, v in
            self?.effectHandles[h]?.alpha = v
        }
        let effectGetProperty: @convention(block) (Int, String) -> JSValue = { [weak self] h, key in
            guard let self else { return JSValue(nullIn: JSContext.current())! }
            let val = self.effectHandles[h]?.getProperty(key) ?? .null
            return ScriptValueBridge.jsValue(from: val, in: self.context)
        }
        let effectSetProperty: @convention(block) (Int, String, JSValue) -> Void = { [weak self] h, key, v in
            guard let self, let effect = self.effectHandles[h] else { return }
            effect.setProperty(key, value: ScriptValueBridge.scriptValue(from: v, in: self.context))
        }

        let animGetName: @convention(block) (Int) -> String = { [weak self] h in
            self?.animationHandles[h]?.name ?? ""
        }
        let animGetFrame: @convention(block) (Int) -> Double = { [weak self] h in
            self?.animationHandles[h]?.frame ?? 0
        }
        let animSetFrame: @convention(block) (Int, Double) -> Void = { [weak self] h, v in
            self?.animationHandles[h]?.frame = v
        }
        let animGetFrameCount: @convention(block) (Int) -> Int = { [weak self] h in
            self?.animationHandles[h]?.frameCount ?? 0
        }
        let animGetRate: @convention(block) (Int) -> Double = { [weak self] h in
            self?.animationHandles[h]?.rate ?? 1.0
        }
        let animSetRate: @convention(block) (Int, Double) -> Void = { [weak self] h, v in
            self?.animationHandles[h]?.rate = v
        }
        let animGetBlend: @convention(block) (Int) -> Double = { [weak self] h in
            self?.animationHandles[h]?.blend ?? 1.0
        }
        let animSetBlend: @convention(block) (Int, Double) -> Void = { [weak self] h, v in
            self?.animationHandles[h]?.blend = v
        }
        let animIsPlaying: @convention(block) (Int) -> Bool = { [weak self] h in
            self?.animationHandles[h]?.isPlaying ?? false
        }
        let animPlay: @convention(block) (Int) -> Void = { [weak self] h in
            self?.animationHandles[h]?.play()
        }
        let animPause: @convention(block) (Int) -> Void = { [weak self] h in
            self?.animationHandles[h]?.pause()
        }
        let animStop: @convention(block) (Int) -> Void = { [weak self] h in
            self?.animationHandles[h]?.stop()
        }

        bridge.setObject(unsafeBitCast(effectGetName, to: AnyObject.self), forKeyedSubscript: "effectGetName" as NSString)
        bridge.setObject(unsafeBitCast(effectGetVisible, to: AnyObject.self), forKeyedSubscript: "effectGetVisible" as NSString)
        bridge.setObject(unsafeBitCast(effectSetVisible, to: AnyObject.self), forKeyedSubscript: "effectSetVisible" as NSString)
        bridge.setObject(unsafeBitCast(effectGetAlpha, to: AnyObject.self), forKeyedSubscript: "effectGetAlpha" as NSString)
        bridge.setObject(unsafeBitCast(effectSetAlpha, to: AnyObject.self), forKeyedSubscript: "effectSetAlpha" as NSString)
        bridge.setObject(unsafeBitCast(effectGetProperty, to: AnyObject.self), forKeyedSubscript: "effectGetProperty" as NSString)
        bridge.setObject(unsafeBitCast(effectSetProperty, to: AnyObject.self), forKeyedSubscript: "effectSetProperty" as NSString)

        bridge.setObject(unsafeBitCast(animGetName, to: AnyObject.self), forKeyedSubscript: "animGetName" as NSString)
        bridge.setObject(unsafeBitCast(animGetFrame, to: AnyObject.self), forKeyedSubscript: "animGetFrame" as NSString)
        bridge.setObject(unsafeBitCast(animSetFrame, to: AnyObject.self), forKeyedSubscript: "animSetFrame" as NSString)
        bridge.setObject(unsafeBitCast(animGetFrameCount, to: AnyObject.self), forKeyedSubscript: "animGetFrameCount" as NSString)
        bridge.setObject(unsafeBitCast(animGetRate, to: AnyObject.self), forKeyedSubscript: "animGetRate" as NSString)
        bridge.setObject(unsafeBitCast(animSetRate, to: AnyObject.self), forKeyedSubscript: "animSetRate" as NSString)
        bridge.setObject(unsafeBitCast(animGetBlend, to: AnyObject.self), forKeyedSubscript: "animGetBlend" as NSString)
        bridge.setObject(unsafeBitCast(animSetBlend, to: AnyObject.self), forKeyedSubscript: "animSetBlend" as NSString)
        bridge.setObject(unsafeBitCast(animIsPlaying, to: AnyObject.self), forKeyedSubscript: "animIsPlaying" as NSString)
        bridge.setObject(unsafeBitCast(animPlay, to: AnyObject.self), forKeyedSubscript: "animPlay" as NSString)
        bridge.setObject(unsafeBitCast(animPause, to: AnyObject.self), forKeyedSubscript: "animPause" as NSString)
        bridge.setObject(unsafeBitCast(animStop, to: AnyObject.self), forKeyedSubscript: "animStop" as NSString)
    }
}
