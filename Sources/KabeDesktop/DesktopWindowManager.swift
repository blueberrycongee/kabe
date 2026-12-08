import AppKit
import CoreGraphics
import Foundation

public struct DesktopWindowSyncResult: Sendable, Equatable {
    public var addedDisplays: [DisplayID]
    public var removedDisplays: [DisplayID]
    public var updatedDisplays: [DisplayID]

    public init(addedDisplays: [DisplayID] = [], removedDisplays: [DisplayID] = [], updatedDisplays: [DisplayID] = []) {
        self.addedDisplays = addedDisplays
        self.removedDisplays = removedDisplays
        self.updatedDisplays = updatedDisplays
    }
}


private final class NotificationObserverToken: @unchecked Sendable {
    private let observer: any NSObjectProtocol

    init(observer: any NSObjectProtocol) {
        self.observer = observer
    }

    func remove() {
        NotificationCenter.default.removeObserver(observer)
    }
}

/// Creates and owns one borderless desktop-level window per attached display.
/// Windows are non-input-bearing, join every Space, and are reclaimed synchronously when a
/// display disappears so hotplug cannot leave zombie windows behind.
@MainActor
public final class DesktopWindowManager: NSObject {
    public private(set) var displays: [DisplayDescriptor]
    public private(set) var windowsByDisplay: [DisplayID: NSWindow] = [:]

    /// `0` exactly matches the desktop window level. The default `+1` keeps Kabe above the
    /// native static desktop picture but below desktop icons and all normal application windows.
    public var windowLevelOffset: Int
    public var ordersWindowsVisible: Bool

    public var onDisplaysChanged: (@MainActor ([DisplayDescriptor], DesktopWindowSyncResult) -> Void)?

    private var screenParametersObserver: NotificationObserverToken?

    public init(
        displays: [DisplayDescriptor]? = nil,
        windowLevelOffset: Int = 1,
        ordersWindowsVisible: Bool = true,
        observesScreenParameterChanges: Bool = true
    ) {
        self.displays = displays ?? []
        self.windowLevelOffset = windowLevelOffset
        self.ordersWindowsVisible = ordersWindowsVisible
        super.init()

        if displays == nil {
            self.displays = DisplayDescriptor.enumerateScreens()
        }
        synchronizeWindows(with: self.displays)

        if observesScreenParameterChanges {
            let observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshDisplaysFromSystem()
                }
            }
            screenParametersObserver = NotificationObserverToken(observer: observer)
        }
    }

    deinit {
        screenParametersObserver?.remove()
    }

    @discardableResult
    public func refreshDisplaysFromSystem() -> DesktopWindowSyncResult {
        synchronizeWindows(with: DisplayDescriptor.enumerateScreens())
    }

    @discardableResult
    public func synchronizeWindows(with newDisplays: [DisplayDescriptor]) -> DesktopWindowSyncResult {
        let sortedDisplays = newDisplays.sorted { $0.id < $1.id }
        let newIDs = Set(sortedDisplays.map(\.id))
        let oldIDs = Set(windowsByDisplay.keys)

        var added: [DisplayID] = []
        var removed: [DisplayID] = []
        var updated: [DisplayID] = []

        for display in sortedDisplays {
            if let window = windowsByDisplay[display.id] {
                if window.frame != display.frame {
                    window.setFrame(display.frame, display: ordersWindowsVisible)
                    updated.append(display.id)
                }
                configure(window: window, for: display)
                if ordersWindowsVisible, window.contentView != nil {
                    window.orderFrontRegardless()
                }
            } else {
                let window = makeWindow(for: display)
                windowsByDisplay[display.id] = window
                added.append(display.id)
            }
        }

        for removedID in oldIDs.subtracting(newIDs).sorted() {
            if let window = windowsByDisplay.removeValue(forKey: removedID) {
                window.contentView = nil
                window.close()
            }
            removed.append(removedID)
        }

        displays = sortedDisplays
        let result = DesktopWindowSyncResult(addedDisplays: added.sorted(), removedDisplays: removed, updatedDisplays: updated.sorted())
        if !result.addedDisplays.isEmpty || !result.removedDisplays.isEmpty || !result.updatedDisplays.isEmpty {
            onDisplaysChanged?(sortedDisplays, result)
        }
        return result
    }

    public func display(for id: DisplayID) -> DisplayDescriptor? {
        displays.first { $0.id == id }
    }

    public func window(for id: DisplayID) -> NSWindow? {
        windowsByDisplay[id]
    }

    public func setContentView(_ view: NSView?, for id: DisplayID) {
        guard let window = windowsByDisplay[id] else { return }
        if window.contentView === view { return }
        if let view {
            view.frame = window.contentLayoutRect
            view.autoresizingMask = [.width, .height]
        }
        window.contentView = view
        if view == nil { window.orderOut(nil) }
        else if ordersWindowsVisible { window.orderFrontRegardless() }
    }

    public func setWindowLevelOffset(_ offset: Int) {
        windowLevelOffset = offset
        for window in windowsByDisplay.values {
            window.level = Self.desktopWallpaperLevel(offset: offset)
        }
    }

    public func teardown() {
        screenParametersObserver?.remove()
        screenParametersObserver = nil
        for window in windowsByDisplay.values {
            window.contentView = nil
            window.close()
        }
        windowsByDisplay.removeAll()
    }

    public static func desktopWallpaperLevel(offset: Int = 1) -> NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + offset)
    }

    private func makeWindow(for display: DisplayDescriptor) -> NSWindow {
        let window = NSWindow(
            contentRect: display.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        configure(window: window, for: display)
        return window
    }

    private func configure(window: NSWindow, for display: DisplayDescriptor) {
        window.level = Self.desktopWallpaperLevel(offset: windowLevelOffset)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.styleMask = [.borderless]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.title = "Kabe Wallpaper \(display.id)"
        window.animationBehavior = .none
    }
}
