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

/// Chromium/Electron `AXManualAccessibility` policy & self-PID deadlock guards.
public enum SafeAXPolicy {
    /// Per-call AX IPC messaging timeout (`40 ms`) and total walk budget (`120 ms`).
    public static let messagingTimeoutSeconds: Float = 0.040
    public static let totalWalkBudgetSeconds: TimeInterval = 0.120

    /// Apps where enabling `AXManualAccessibility` degrades editor performance into screen-reader mode.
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
