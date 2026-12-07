import AppKit
import CoreGraphics
import Foundation

public struct DisplayID: RawRepresentable, Codable, Sendable, Hashable, Comparable, CustomStringConvertible {
    public var rawValue: CGDirectDisplayID

    public init(rawValue: CGDirectDisplayID) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: CGDirectDisplayID) {
        self.rawValue = rawValue
    }

    public static func < (lhs: DisplayID, rhs: DisplayID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { String(rawValue) }
}

public struct DisplayDescriptor: Sendable, Equatable, Codable {
    public var id: DisplayID
    public var name: String
    public var frame: CGRect
    public var visibleFrame: CGRect
    public var backingScaleFactor: CGFloat
    public var isMain: Bool
    public var refreshRate: Double

    public init(
        id: DisplayID,
        name: String = "Display",
        frame: CGRect,
        visibleFrame: CGRect? = nil,
        backingScaleFactor: CGFloat = 1,
        isMain: Bool = false,
        refreshRate: Double = 60
    ) {
        self.id = id
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame ?? frame
        self.backingScaleFactor = backingScaleFactor
        self.isMain = isMain
        self.refreshRate = refreshRate
    }

    @MainActor
    public init(screen: NSScreen) {
        let rawID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let displayID = DisplayID(rawID)
        let modeRefreshRate = CGDisplayCopyDisplayMode(displayID.rawValue)?.refreshRate ?? 0
        self.init(
            id: displayID,
            name: screen.localizedName,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            backingScaleFactor: screen.backingScaleFactor,
            isMain: screen == NSScreen.main,
            refreshRate: modeRefreshRate > 0 ? modeRefreshRate : Double(max(1, screen.maximumFramesPerSecond))
        )
    }

    public func contains(globalPoint: CGPoint) -> Bool {
        frame.contains(globalPoint)
    }

    /// Converts a bottom-left-origin AppKit global point to bottom-left-origin normalized display coordinates.
    public func normalizedPoint(forGlobalPoint point: CGPoint) -> CGPoint? {
        guard frame.width > 0, frame.height > 0, contains(globalPoint: point) else { return nil }
        return CGPoint(
            x: min(1, max(0, (point.x - frame.minX) / frame.width)),
            y: min(1, max(0, (point.y - frame.minY) / frame.height))
        )
    }

    @MainActor
    public static func enumerateScreens() -> [DisplayDescriptor] {
        NSScreen.screens.map(DisplayDescriptor.init(screen:)).sorted { $0.id < $1.id }
    }

    public static func unionFrame(of displays: [DisplayDescriptor]) -> CGRect {
        guard let first = displays.first else { return .zero }
        return displays.dropFirst().reduce(first.frame) { partial, display in
            partial.union(display.frame)
        }
    }
}

public enum DisplayAssignmentMode: String, Codable, Sendable, Equatable {
    case independent
    case span
    case clone
}
