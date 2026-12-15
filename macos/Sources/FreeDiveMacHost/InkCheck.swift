import SwiftUI
import AppKit
import WebKit

/// Load the actual file under its CSP, without showing windows or posting input.
@MainActor
func checkInk(_ directory: URL) {
    let manager = OverlayPanelManager()
    manager.install(directory: directory, visible: false)
    precondition(!manager.panels.isEmpty && manager.panels.count == NSScreen.screens.count)
    precondition(manager.ownWindowNumbers.count == manager.panels.count)
    for (id, panel) in manager.panels {
        precondition(panel.ignoresMouseEvents && !panel.isKeyWindow && !panel.canBecomeKey)
        let surface = manager.surfaces[id]!
        let deadline = Date().addingTimeInterval(15)
        while !surface.ready && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(surface.ready, "Ink entry point did not load")
        let bounds = CGDisplayBounds(id)
        precondition(bounds.origin == surface.origin)
        surface.draw(["op": "draw_text", "id": "check", "text": "<img>", "position":
                        ["x": bounds.minX + 13, "y": bounds.minY + 29]])
        var passed = false
        surface.web.evaluateJavaScript("""
            (() => {
                const node = document.getElementById('model-ink-check');
                const ok = node.textContent === '<img>' && !node.children.length &&
                    node.style.left === '13px' && node.style.top === '29px';
                window.freeDiveDispatch({op:'clear_ink'});
                return ok && !document.getElementById('model-ink-check');
            })()
            """) { value, _ in passed = value as? Bool == true }
        while !passed && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(passed, "Ink origin, escaping or teardown failed")
    }
    manager.removeAll()
    precondition(manager.ownWindowNumbers.isEmpty)
    print("WebKit ink checks passed on \(NSScreen.screens.count) display(s)")
}

/// Exercise real AppKit layout without making an approval window key.
@MainActor
func checkNativeControls() {
    for status in SessionStatus.allCases {
        let view = NSHostingView(rootView: SessionStrip(status: status, scope: "Demo", stop: {}))
        let size = view.fittingSize
        precondition(size.width >= 100 && size.width < 600 && size.height >= 44 && size.height < 120)
    }
    let screen = NSScreen.screens[0].visibleFrame
    let target = CGRect(x: screen.midX, y: screen.midY, width: 100, height: 32)
    for effect in ReviewEffect.allCases {
        let panel = ReviewPanel(effect: effect, target: target, visible: screen, tag: 1, currentRevision: { 1 })!
        precondition(!panel.isVisible && panel.canBecomeKey && !panel.canBecomeMain)
        precondition(screen.contains(panel.frame) && !target.intersects(panel.frame))
        let views = (panel.contentView as! NSBox).contentView!.subviews
        precondition(views.count == 4)
        for field in views.compactMap({ $0 as? NSTextField }) {
            precondition(field.intrinsicContentSize.width <= field.bounds.width, "Truncated approval details")
        }
        let buttons = views.compactMap { $0 as? NSButton }
        precondition(buttons.count == 2 && buttons.allSatisfy { $0.keyEquivalent.isEmpty })
    }
    print("Native Bloom and approval layout checks passed")
}
