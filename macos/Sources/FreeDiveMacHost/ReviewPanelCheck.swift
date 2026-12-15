import AppKit
import FreeDiveMacCore

/// Direct, in-process events only. No event posting or physical provenance.
@MainActor
func checkReviewPanel() {
    let screen = NSScreen.screens[0].visibleFrame
    let draft = CGRect(x: screen.midX - 150, y: screen.minY + 10, width: 300, height: 150)
    let action = CGPoint(x: ApprovalCue.action.midX, y: ApprovalCue.action.midY)
    let hint = CGPoint(x: ApprovalCue.hint.midX, y: ApprovalCue.hint.midY)
    let cancel = CGPoint(x: ApprovalCue.cancel.midX, y: ApprovalCue.cancel.midY)
    let outside = CGPoint(x: -10, y: -10)

    func review(held: Bool = false, approveByTab: Bool = false, expected: ApprovalDecision,
                exercise: (ReviewPanel, (UInt16, Bool) -> Void, (NSEvent.EventType, CGPoint) -> Void) -> Void) {
        var now: UInt64 = 1_000_000_000
        var decisions: [ApprovalDecision] = []
        let panel = ReviewPanel(effect: .payment, target: draft, visible: screen, tag: 1,
                                currentRevision: { 1 }, verify: { _ in .fixture },
                                clock: { now }, tabDown: { held })!
        panel.alphaValue = 0
        panel.present { decisions.append($0) }
        precondition(panel.isKeyWindow && decisions.isEmpty && panel.frame.minY >= draft.maxY)
        func timestamp() -> TimeInterval {
            now += 1_000_000
            return Double(now) / 1e9
        }
        func key(_ code: UInt16, _ down: Bool) {
            let event = NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero,
                modifierFlags: [], timestamp: timestamp(), windowNumber: panel.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
            panel.sendEvent(event)
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: timestamp(), windowNumber: panel.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!
            panel.sendEvent(event)
        }
        if expected == .simulated {
            if !held { key(48, true) } // 1 ms after presentation
            now += 400_000_000
            key(48, true) // still held
            precondition(decisions.isEmpty)
            key(48, false)
            if approveByTab {
                key(48, true) // continuing to tab through a form
                precondition(decisions.isEmpty)
                key(48, false)
                now += 300_000_000
            }
        }
        exercise(panel, key, mouse)
        precondition(!panel.isVisible)
        panel.cancelReview()
        precondition(decisions == [expected], "Unexpected review result: \(decisions)")
    }

    review(held: true, approveByTab: true, expected: .simulated) { _, key, _ in key(48, true) }
    review(approveByTab: true, expected: .simulated) { _, key, _ in key(48, true) }
    for code: UInt16 in [53, 0] {
        review(expected: .cancelled) { _, key, _ in key(code, true) }
    }
    review(expected: .cancelled) { panel, _, _ in panel.cancelOperation(nil) }
    review(expected: .cancelled) { panel, _, _ in panel.resignKey() }
    review(expected: .cancelled) { _, _, mouse in mouse(.leftMouseDown, cancel) }
    review(expected: .simulated) { panel, _, mouse in
        mouse(.leftMouseUp, action)
        mouse(.leftMouseDown, hint)
        mouse(.leftMouseUp, hint)
        mouse(.leftMouseDown, outside)
        mouse(.leftMouseUp, action)
        mouse(.leftMouseDown, action)
        mouse(.leftMouseDragged, action)
        mouse(.leftMouseUp, action)
        mouse(.leftMouseDown, action)
        mouse(.leftMouseUp, outside)
        mouse(.leftMouseUp, action)
        precondition(panel.isVisible)
        mouse(.leftMouseDown, action)
        mouse(.leftMouseUp, action)
    }
    print("Native review panel event checks passed (simulated)")
}
