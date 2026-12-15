import AppKit
import Foundation
import FreeDiveMacCore
import WebKit

/// Multi-Display 3-Role Native Overlay Factory.
///
/// Planned integration (this factory only configures individual panels):
/// 1. One permanent `ignoresMouseEvents = true` ink `NSPanel` per active `CGDirectDisplayID`
///    (translating global top-left coordinates to display-local CSS offsets so negative-origin
///    external monitors render annotations cleanly).
/// 2. `orbPanel` and `confirmPillPanel` are native `.nonactivatingPanel` windows owned
///    exclusively by the trusted Swift host (outside the model ink WebView). While confirmation
///    is pending, host HID injection pauses and the confirmation panel rejects events carrying
///    our synthetic `CGEventField.eventSourceUserData` tag.
/// 3. Capture should include only approved content and mask protected regions.
@MainActor
public final class OverlayPanelManager {
    public private(set) var ownWindowNumbers: Set<Int> = []
    public private(set) var inkPanelsByDisplay: [CGDirectDisplayID: NSPanel] = [:]

    public init() {}

    public func makeOverlayPanel(
        frame: NSRect,
        clickThrough: Bool
    ) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = clickThrough
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        ownWindowNumbers.insert(panel.windowNumber)
        return panel
    }
}
