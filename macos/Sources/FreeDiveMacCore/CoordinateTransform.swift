import CoreGraphics
import Foundation

/// Coordinate transforms between canonical top-left wire space (`AXUIElement` / `CGEvent`)
/// and macOS `AppKit` bottom-left space (`NSScreen` / `NSPanel`).
public struct MacCoordinateTransform: Sendable {
    public let primaryDisplayHeight: CGFloat

    public init(primaryDisplayHeight: CGFloat) {
        self.primaryDisplayHeight = primaryDisplayHeight
    }

    public static func livePrimaryDisplay() -> MacCoordinateTransform {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return MacCoordinateTransform(primaryDisplayHeight: bounds.height)
    }

    /// Converts top-left logical point (`CGEvent` / `AXUIElement`) to `AppKit` point.
    /// Invariant: uses ONLY `primaryDisplayHeight`, never a secondary monitor's height.
    public func appKitPoint(fromTopLeft point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts `AppKit` point back to top-left logical point.
    public func topLeftPoint(fromAppKit point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Reflecting a rect about the primary display's midline is its own inverse.
    public func topLeftRect(fromAppKit rect: CGRect) -> CGRect {
        appKitRect(fromTopLeft: rect)
    }

    /// Converts top-left logical rect to `AppKit` frame rect.
    public func appKitRect(fromTopLeft rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - rect.origin.y - rect.size.height,
            width: rect.size.width,
            height: rect.size.height
        )
    }
}

/// Proposed AX timeout constants & Chromium `AXManualAccessibility` eligibility policy.
/// (Actual `AXUIElement` traversal and `libproc` TTY inspection land in Milestone 1/2.)
public enum SafeAXPolicy {
    /// Proposed per-element AX IPC messaging timeout (`40 ms`) and total walk deadline (`120 ms`).
    public static let proposedMessagingTimeoutSeconds: Float = 0.040
    public static let proposedTotalWalkDeadlineSeconds: TimeInterval = 0.120

    /// Apps where enabling `AXManualAccessibility` degrades editor responsiveness.
    public static let manualAccessibilityBlocklist: Set<String> = [
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.tinyspeck.slackmacgap"
    ]

    public static func shouldWakeChromiumAX(bundleIdentifier: String?, frameworks: [String]) -> Bool {
        if let bundle = bundleIdentifier?.lowercased(),
           manualAccessibilityBlocklist.contains(bundle) {
            return false
        }
        let electronMarkers = [
            "Electron Framework",
            "Chromium Framework",
            "Google Chrome Framework",
            "Brave Browser Framework",
            "Microsoft Edge Framework",
            "Vivaldi Framework"
        ]
        return frameworks.contains { fw in
            electronMarkers.contains { marker in fw.localizedCaseInsensitiveContains(marker) }
        }
    }
}

/// Synthetic `CGEvent` tagging helper using `CGEventField.eventSourceUserData`.
/// Note: end-to-end survival from `.cghidEventTap` post to `.cgSessionEventTap` listener
/// will be empirically verified during Milestone 0/1 live macOS input testing.
public enum SyntheticEventTagging {
    public static func tag(_ event: CGEvent, magicTag: Int64) {
        event.setIntegerValueField(.eventSourceUserData, value: magicTag)
    }

    public static func isTagged(_ event: CGEvent, magicTag: Int64) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == magicTag
    }
}
