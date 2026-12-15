import CoreGraphics
import Foundation
import FreeDiveMacCore

let transform = MacCoordinateTransform(primaryDisplayHeight: 982.0)

// Negative-origin monitor above primary display
let pt = transform.appKitPoint(fromTopLeft: CGPoint(x: 120, y: -300))
precondition(pt == CGPoint(x: 120, y: 1282), "Expected (120, 1282), got \(pt)")
precondition(transform.topLeftPoint(fromAppKit: pt) == CGPoint(x: 120, y: -300))

let rect = transform.appKitRect(fromTopLeft: CGRect(x: 50, y: -400, width: 200, height: 80))
precondition(rect == CGRect(x: 50, y: 1302, width: 200, height: 80))

// Chromium AX wake rules: wake Discord/Electron, never wake VS Code or Slack
precondition(
    SafeAXPolicy.shouldWakeChromiumAX(
        bundleIdentifier: "com.hnc.Discord",
        frameworks: ["Electron Framework.framework"]
    ) == true
)
precondition(
    SafeAXPolicy.shouldWakeChromiumAX(
        bundleIdentifier: "com.microsoft.vscode",
        frameworks: ["Electron Framework.framework"]
    ) == false
)
precondition(
    SafeAXPolicy.shouldWakeChromiumAX(
        bundleIdentifier: "com.tinyspeck.slackmacgap",
        frameworks: ["Electron Framework.framework"]
    ) == false
)

// CGEvent userData tagging helper roundtrip on an in-memory CGEvent
if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left) {
    let magic: Int64 = 0x4644_5359_4E54_4831
    precondition(!SyntheticEventTagging.isTagged(ev, magicTag: magic))
    SyntheticEventTagging.tag(ev, magicTag: magic)
    precondition(SyntheticEventTagging.isTagged(ev, magicTag: magic))
}

// Use in-memory events only. No global monitor or real keyboard injection.
let tab = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true)!
tab.timestamp = 101
tab.flags = []
let tag: Int64 = 0x4644_5359_4E54_4831
func accepts(_ event: CGEvent, focused: Bool = true, verified: Bool = true) -> Bool {
    ApprovalInput.acceptsTab(event, panelFocused: focused, physicalOriginVerified: verified,
                             armedAt: 100, syntheticTag: tag)
}
precondition(accepts(tab))
precondition(!accepts(tab, focused: false))
precondition(!accepts(tab, verified: false))
tab.timestamp = 100
precondition(!accepts(tab))
tab.timestamp = 102
tab.flags = .maskShift
precondition(!accepts(tab))
tab.flags = []
tab.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
precondition(!accepts(tab))
tab.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
SyntheticEventTagging.tag(tab, magicTag: tag)
precondition(!accepts(tab))

let screen = CGRect(x: -1440, y: -200, width: 1440, height: 870)
for y in [-198, 610] {
    let anchor = CGRect(x: -50.5, y: CGFloat(y) + 0.5, width: 45, height: 30)
    let frame = ApprovalPlacement.frame(target: anchor, visible: screen, size: CGSize(width: 300, height: 120))!
    precondition(frame == frame.integral && screen.contains(frame) && !frame.intersects(anchor))
}
precondition(ApprovalPlacement.frame(target: .zero, visible: screen, size: .zero) == nil)

let request = PendingApproval(revision: 7, armedAt: 100, expires: 200)
@MainActor func decision(_ event: CGEvent, now: UInt64 = 150, revision: Int = 7,
              origin: GestureOrigin = .physical, held: Bool = false, inside: Bool = true) -> ApprovalDecision {
    var pending = request
    return pending.receive(event, now: now, revision: revision, focused: true,
                           origin: origin, held: held, inside: inside, tag: tag)
}
precondition(decision(tab) == .waiting) // tagged
let fresh = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true)!
fresh.flags = []
fresh.timestamp = 125
precondition(decision(fresh, held: true) == .waiting)
precondition(decision(fresh, origin: .unverified) == .waiting)
precondition(decision(fresh, revision: 8) == .cancelled)
precondition(decision(fresh, now: 200) == .cancelled)
precondition(decision(fresh) == .approved)
precondition(decision(fresh, origin: .fixture) == .simulated)
var lostFocus = request
for focused in [false, true] {
    precondition(lostFocus.receive(fresh, now: 150, revision: 7, focused: focused, origin: .physical,
                                   held: false, inside: false, tag: tag) == .cancelled)
}
let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left)!
down.timestamp = 110
up.timestamp = 120
down.flags = []
up.flags = []
down.setIntegerValueField(.mouseEventClickState, value: 1)
up.setIntegerValueField(.mouseEventClickState, value: 1)
precondition(decision(up) == .waiting)
for accepted in [true, false] {
    var pending = request
    @MainActor func input(_ event: CGEvent, inside: Bool = true) -> ApprovalDecision {
        pending.receive(event, now: 140, revision: 7, focused: true,
                        origin: .physical, held: false, inside: inside, tag: tag)
    }
    precondition(input(down) == .waiting)
    precondition(input(up, inside: accepted) == (accepted ? .approved : .waiting))
    precondition(input(up) != .approved)
}
for origin in [GestureOrigin.fixture, .physical, .unverified] {
    var pending = request
    let first = pending.receive(down, now: 140, revision: 7, focused: true, origin: origin,
                                held: false, inside: true, tag: tag)
    precondition(first == .waiting)
    let result = pending.receive(up, now: 140, revision: 7, focused: true, origin: .fixture,
                                 held: false, inside: true, tag: tag)
    precondition(result == (origin == .fixture ? .simulated : .waiting))
}
fresh.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
precondition(decision(fresh) == .waiting)
SyntheticEventTagging.tag(down, magicTag: tag)
var syntheticClick = request
for event in [down, up] {
    precondition(syntheticClick.receive(event, now: 140, revision: 7, focused: true, origin: .physical,
                                        held: false, inside: true, tag: tag) == .waiting)
}
print("All FreeDiveMacCore invariant checks passed.")
