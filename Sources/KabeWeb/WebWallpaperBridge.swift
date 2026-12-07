import Foundation
import KabeCore
import WebKit

public enum WebPointerEventKind: String, Sendable, Equatable {
    case mousemove
    case mousedown
    case mouseup
    case wheel
}

public enum WebMediaListenerKind: String, Sendable, Equatable {
    case status
    case properties
    case thumbnail
    case timeline
}

/// Generates the Wallpaper Engine Web compatibility layer and the small JavaScript entry
/// points used by `WebWallpaperEngine` to communicate with a page.
///
/// The injected dispatcher intentionally replays the latest user/general properties when a
/// wallpaper assigns `window.wallpaperPropertyListener` later during page startup. This removes
/// the common document-start race where native properties are delivered before page scripts run.
public struct WebWallpaperBridge: Sendable, Equatable {
    public var installsAnimationFrameHook: Bool
    public var exposesMediaListeners: Bool

    public let javaScriptSource: String

    public init(installsAnimationFrameHook: Bool = true, exposesMediaListeners: Bool = true) {
        self.installsAnimationFrameHook = installsAnimationFrameHook
        self.exposesMediaListeners = exposesMediaListeners
        self.javaScriptSource = Self.makeJavaScriptSource(
            installsAnimationFrameHook: installsAnimationFrameHook,
            exposesMediaListeners: exposesMediaListeners
        )
    }

    @MainActor
    public func makeUserScript(forMainFrameOnly: Bool = true) -> WKUserScript {
        WKUserScript(
            source: javaScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: forMainFrameOnly
        )
    }

    public static func applyUserPropertiesScript(_ properties: [String: UserPropertyValue]) throws -> String {
        let json = try wrappedPropertiesJSON(properties)
        return invocationScript(method: "applyUserProperties", payloadJSON: json)
    }

    public static func applyGeneralPropertiesScript(
        fps: Int? = nil,
        properties: [String: UserPropertyValue] = [:]
    ) throws -> String {
        var merged = properties
        if let fps {
            merged["fps"] = .number(Double(max(0, fps)))
        }
        let json = try wrappedPropertiesJSON(merged)
        return invocationScript(method: "applyGeneralProperties", payloadJSON: json)
    }

    public static func setPausedScript(_ isPaused: Bool) -> String {
        "window.__kabeWallpaperBridge && window.__kabeWallpaperBridge.setPaused(\(isPaused ? "true" : "false"));"
    }

    public static func audioSpectrumScript(_ spectrum128: [Float]) -> String {
        let clamped = spectrum128.prefix(128).map { value -> String in
            guard value.isFinite else { return "0" }
            return formatJavaScriptNumber(Double(min(1, max(0, value))))
        }
        return "window.__kabeWallpaperBridge && window.__kabeWallpaperBridge.dispatchAudioSpectrum([\(clamped.joined(separator: ","))]);"
    }

    public static func audioSpectrumScript(snapshot: AudioSpectrumSnapshot) -> String {
        audioSpectrumScript(snapshot.left64 + snapshot.right64)
    }

    public static func pointerEventScript(
        kind: WebPointerEventKind,
        normalizedX: Double,
        normalizedY: Double,
        leftDown: Bool = false,
        wheelDeltaX: Double = 0,
        wheelDeltaY: Double = 0
    ) -> String {
        let x = formatJavaScriptNumber(min(1, max(0, normalizedX)))
        let y = formatJavaScriptNumber(min(1, max(0, normalizedY)))
        let deltaX = formatJavaScriptNumber(wheelDeltaX)
        let deltaY = formatJavaScriptNumber(wheelDeltaY)
        return "window.__kabeWallpaperBridge && window.__kabeWallpaperBridge.dispatchPointerEvent(\"\(kind.rawValue)\",\(x),\(y),{leftDown:\(leftDown ? "true" : "false"),deltaX:\(deltaX),deltaY:\(deltaY)});"
    }

    public static func mediaListenerScript(kind: WebMediaListenerKind, payloadJSON: String) -> String {
        let payload = payloadJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : payloadJSON
        return invocationScript(method: "dispatchMedia\(kind.rawValue.capitalized)", payloadJSON: payload)
    }

    public static func setMutedScript(_ muted: Bool) -> String {
        "window.__kabeWallpaperBridge && window.__kabeWallpaperBridge.setMuted(\(muted ? "true" : "false"));"
    }

    /// Converts Kabe user properties into Wallpaper Engine's `{ key: { value: ... } }` shape.
    /// Color values are the canonical `"r g b"` string with components clamped to 0...1.
    public static func wrappedPropertiesJSON(_ properties: [String: UserPropertyValue]) throws -> String {
        var object: [String: Any] = [:]
        for key in properties.keys.sorted() {
            guard let value = properties[key] else { continue }
            object[key] = ["value": javaScriptValue(for: value)]
        }
        return try serializedJSON(object)
    }

    public static func colorString(r: Double, g: Double, b: Double) -> String {
        [r, g, b].map { component in
            formatJavaScriptNumber(min(1, max(0, component)))
        }.joined(separator: " ")
    }

    static func javaScriptValue(for value: UserPropertyValue) -> Any {
        switch value {
        case .bool(let value): return value
        case .number(let value): return value.isFinite ? value : 0
        case .string(let value): return value
        case .color(let r, let g, let b): return colorString(r: r, g: g, b: b)
        }
    }

    static func serializedJSON(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw KabeError.invalidFormat("User properties cannot be represented as JSON")
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let string = String(data: data, encoding: .utf8) else {
            throw KabeError.invalidFormat("User property JSON is not UTF-8")
        }
        return string
    }

    private static func invocationScript(method: String, payloadJSON: String) -> String {
        "window.__kabeWallpaperBridge && window.__kabeWallpaperBridge.\(method)(\(payloadJSON));"
    }

    static func formatJavaScriptNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int(value))
        }
        var string = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
        while string.contains(".") && string.hasSuffix("0") { string.removeLast() }
        if string.hasSuffix(".") { string.removeLast() }
        return string
    }

    private static func makeJavaScriptSource(installsAnimationFrameHook: Bool, exposesMediaListeners: Bool) -> String {
        let rafHook = installsAnimationFrameHook ? animationFrameHookJavaScript : ""
        let media = exposesMediaListeners ? mediaListenerJavaScript : ""
        return """
        (function() {
            'use strict';
            if (window.__kabeWallpaperBridge) { return; }

            var propertyListener = window.wallpaperPropertyListener || {};
            var pendingUserProperties = null;
            var pendingGeneralProperties = null;
            var paused = false;
            var muted = false;
            var audioListeners = [];

            function callPropertyListener(method, args) {
                try {
                    if (propertyListener && typeof propertyListener[method] === 'function') {
                        return propertyListener[method].apply(propertyListener, args);
                    }
                } catch (error) {
                    console.error('[Kabe] wallpaperPropertyListener.' + method + ' failed', error);
                }
                return undefined;
            }

            function dispatchCustomEvent(name, detail) {
                try {
                    window.dispatchEvent(new CustomEvent(name, { detail: detail }));
                } catch (_) {}
            }

            function applyUserProperties(properties) {
                pendingUserProperties = properties || {};
                callPropertyListener('applyUserProperties', [pendingUserProperties]);
                dispatchCustomEvent('kabe:userproperties', pendingUserProperties);
            }

            function applyGeneralProperties(properties) {
                pendingGeneralProperties = properties || {};
                callPropertyListener('applyGeneralProperties', [pendingGeneralProperties]);
                dispatchCustomEvent('kabe:generalproperties', pendingGeneralProperties);
            }

            function setPaused(value) {
                paused = !!value;
                if (window.__kabeSetRAFPaused) {
                    window.__kabeSetRAFPaused(paused);
                }
                callPropertyListener('setPaused', [paused]);
                dispatchCustomEvent('kabe:paused', paused);
            }

            function dispatchAudioSpectrum(spectrum) {
                if (paused || audioListeners.length === 0) { return; }
                var values = Array.isArray(spectrum) ? spectrum.slice(0, 128) : [];
                while (values.length < 128) { values.push(0); }
                audioListeners.slice().forEach(function(callback) {
                    try { callback(values); } catch (error) { console.error('[Kabe] audio listener failed', error); }
                });
            }

            function dispatchPointerEvent(type, normalizedX, normalizedY, options) {
                options = options || {};
                var width = Math.max(1, window.innerWidth || document.documentElement.clientWidth || 1);
                var height = Math.max(1, window.innerHeight || document.documentElement.clientHeight || 1);
                var x = Math.max(0, Math.min(1, normalizedX)) * width;
                // Native desktop coordinates use a bottom-left origin; DOM events use top-left.
                var y = (1 - Math.max(0, Math.min(1, normalizedY))) * height;
                var target = document.elementFromPoint(x, y) || document.body || document.documentElement;
                if (!target) { return; }

                var event;
                if (type === 'wheel') {
                    event = new WheelEvent('wheel', {
                        bubbles: true,
                        cancelable: true,
                        view: window,
                        clientX: x,
                        clientY: y,
                        deltaX: Number(options.deltaX || 0),
                        deltaY: Number(options.deltaY || 0),
                        deltaMode: 0
                    });
                } else {
                    event = new MouseEvent(type, {
                        bubbles: true,
                        cancelable: true,
                        view: window,
                        clientX: x,
                        clientY: y,
                        screenX: x,
                        screenY: y,
                        button: 0,
                        buttons: options.leftDown ? 1 : 0,
                        detail: type === 'mousedown' || type === 'mouseup' ? 1 : 0
                    });
                }
                target.dispatchEvent(event);
            }

            function applyMutedState() {
                try {
                    document.querySelectorAll('audio,video').forEach(function(media) { media.muted = muted; });
                } catch (_) {}
            }

            Object.defineProperty(window, 'wallpaperPropertyListener', {
                configurable: true,
                enumerable: true,
                get: function() { return propertyListener; },
                set: function(nextListener) {
                    propertyListener = nextListener || {};
                    if (pendingUserProperties) { callPropertyListener('applyUserProperties', [pendingUserProperties]); }
                    if (pendingGeneralProperties) { callPropertyListener('applyGeneralProperties', [pendingGeneralProperties]); }
                    callPropertyListener('setPaused', [paused]);
                }
            });

            window.wallpaperRegisterAudioListener = function(callback) {
                if (typeof callback !== 'function') { return function() {}; }
                audioListeners.push(callback);
                return function unregister() {
                    var index = audioListeners.indexOf(callback);
                    if (index >= 0) { audioListeners.splice(index, 1); }
                };
            };

        \(media)

        \(rafHook)

            window.__kabeWallpaperBridge = {
                applyUserProperties: applyUserProperties,
                applyGeneralProperties: applyGeneralProperties,
                setPaused: setPaused,
                dispatchAudioSpectrum: dispatchAudioSpectrum,
                dispatchPointerEvent: dispatchPointerEvent,
                setMuted: function(value) { muted = !!value; applyMutedState(); },
                dispatchMediaStatus: function(payload) { if (window.__kabeMediaDispatchers) { window.__kabeMediaDispatchers.dispatchMediaStatus(payload); } },
                dispatchMediaProperties: function(payload) { if (window.__kabeMediaDispatchers) { window.__kabeMediaDispatchers.dispatchMediaProperties(payload); } },
                dispatchMediaThumbnail: function(payload) { if (window.__kabeMediaDispatchers) { window.__kabeMediaDispatchers.dispatchMediaThumbnail(payload); } },
                dispatchMediaTimeline: function(payload) { if (window.__kabeMediaDispatchers) { window.__kabeMediaDispatchers.dispatchMediaTimeline(payload); } },
                isPaused: function() { return paused; }
            };

            document.addEventListener('DOMContentLoaded', applyMutedState, { once: true });
        })();
        """
    }

    private static let mediaListenerJavaScript = """
            var mediaListeners = {
                status: [],
                properties: [],
                thumbnail: [],
                timeline: []
            };

            function registerMediaListener(kind, callback) {
                if (typeof callback !== 'function') { return function() {}; }
                mediaListeners[kind].push(callback);
                return function unregister() {
                    var index = mediaListeners[kind].indexOf(callback);
                    if (index >= 0) { mediaListeners[kind].splice(index, 1); }
                };
            }

            function dispatchMedia(kind, payload) {
                mediaListeners[kind].slice().forEach(function(callback) {
                    try { callback(payload); } catch (error) { console.error('[Kabe] media ' + kind + ' listener failed', error); }
                });
            }

            window.wallpaperRegisterMediaStatusListener = function(callback) { return registerMediaListener('status', callback); };
            window.wallpaperRegisterMediaPropertiesListener = function(callback) { return registerMediaListener('properties', callback); };
            window.wallpaperRegisterMediaThumbnailListener = function(callback) { return registerMediaListener('thumbnail', callback); };
            window.wallpaperRegisterMediaTimelineListener = function(callback) { return registerMediaListener('timeline', callback); };

            var mediaDispatchers = {
                dispatchMediaStatus: function(payload) { dispatchMedia('status', payload || {}); },
                dispatchMediaProperties: function(payload) { dispatchMedia('properties', payload || {}); },
                dispatchMediaThumbnail: function(payload) { dispatchMedia('thumbnail', payload || {}); },
                dispatchMediaTimeline: function(payload) { dispatchMedia('timeline', payload || {}); }
            };
            window.__kabeMediaDispatchers = mediaDispatchers;
    """

    private static let animationFrameHookJavaScript = """
            (function installRAFHook() {
                if (!window.requestAnimationFrame || window.__kabeRAFHookInstalled) { return; }
                window.__kabeRAFHookInstalled = true;
                var originalRAF = window.requestAnimationFrame.bind(window);
                var originalCancel = window.cancelAnimationFrame ? window.cancelAnimationFrame.bind(window) : function() {};
                var nextID = 1;
                var callbacks = {};
                var realIDs = {};
                var pausedQueue = {};
                var rafPaused = false;

                function schedule(id) {
                    realIDs[id] = originalRAF(function(timestamp) {
                        var callback = callbacks[id];
                        delete callbacks[id];
                        delete realIDs[id];
                        if (callback) { callback(timestamp); }
                    });
                }

                window.requestAnimationFrame = function(callback) {
                    var id = nextID++;
                    callbacks[id] = callback;
                    if (rafPaused) {
                        pausedQueue[id] = callback;
                    } else {
                        schedule(id);
                    }
                    return id;
                };

                window.cancelAnimationFrame = function(id) {
                    delete callbacks[id];
                    if (pausedQueue[id]) { delete pausedQueue[id]; return; }
                    if (realIDs[id]) {
                        originalCancel(realIDs[id]);
                        delete realIDs[id];
                        return;
                    }
                    originalCancel(id);
                };

                window.__kabeSetRAFPaused = function(value) {
                    value = !!value;
                    if (rafPaused === value) { return; }
                    rafPaused = value;
                    if (rafPaused) {
                        Object.keys(realIDs).forEach(function(id) {
                            originalCancel(realIDs[id]);
                            pausedQueue[id] = callbacks[id];
                            delete realIDs[id];
                        });
                    } else {
                        Object.keys(pausedQueue).forEach(function(id) {
                            if (callbacks[id]) { schedule(id); }
                            delete pausedQueue[id];
                        });
                    }
                };
            })();
    """
}
