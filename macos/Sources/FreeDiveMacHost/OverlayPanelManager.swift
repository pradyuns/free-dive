import AppKit
import Foundation
import FreeDiveMacCore
import WebKit

/// 3-Panel Capture-Invisible Overlay Controller (`sharingType = .none`).
///
/// Why 3 panels instead of 1 toggled fullscreen WebView:
/// 1. `canvasPanel` is permanently `ignoresMouseEvents = true` across the whole screen —
///    so live SVG ink, checklists, and scoreboards NEVER steal a click or focus from
///    Chrome 2048, Excalidraw, Illustrator, or Premiere Pro.
/// 2. `orbPanel` is a tiny `.nonactivatingPanel` below the menu bar for status/mute/pause.
/// 3. `confirmPillPanel` is a tiny `.nonactivatingPanel` anchored over `(x, y)` (e.g. Gmail `Send`)
///    only while a Layer 1 Yellow action awaits confirmation.
@MainActor
public final class OverlayPanelManager {
    public private(set) var ownWindowNumbers: Set<Int> = []
    private var canvasPanel: NSPanel?
    private var orbPanel: NSPanel?
    private var confirmPillPanel: NSPanel?

    public init() {}

    public func makeCaptureExcludedPanel(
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
        panel.sharingType = .none // Excluded from ScreenCaptureKit frames
        panel.ignoresMouseEvents = clickThrough
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        ownWindowNumbers.insert(panel.windowNumber)
        return panel
    }
}
