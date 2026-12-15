import CoreGraphics
import Foundation
import FreeDiveMacCore

try await checkCapturePolicy()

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

let draft = CGRect(x: -1200, y: -180, width: 580, height: 260)
let cue = CGSize(width: 270, height: 100)
let above = ApprovalPlacement.frame(target: draft, visible: screen, size: cue)!
precondition(above.minY == draft.maxY + 8 && above.maxX == draft.maxX)
precondition(ApprovalPlacement.frame(target: draft, visible: draft.insetBy(dx: -10, dy: -80), size: cue) == nil)

let request = PendingApproval(revision: 7, armedAt: 100, expires: 500_000_000)
@MainActor func decision(_ event: CGEvent, now: UInt64 = 400_000_000, revision: Int = 7,
              origin: GestureOrigin = .physical, held: Bool = false, inside: Bool = true) -> ApprovalDecision {
    var pending = request
    return pending.receive(event, now: now, revision: revision, focused: true,
                           origin: origin, held: held, inside: inside, tag: tag)
}
tab.timestamp = 300_000_100
precondition(decision(tab) == .waiting) // tagged
let fresh = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true)!
fresh.flags = []
fresh.timestamp = 1_000_100
precondition(decision(fresh) == .waiting)
fresh.timestamp = 300_000_099
precondition(decision(fresh) == .waiting)
fresh.timestamp = 300_000_100
precondition(decision(fresh, now: 300_000_099) == .waiting)
precondition(decision(fresh, held: true) == .waiting)
precondition(decision(fresh, origin: .unverified) == .waiting)
precondition(decision(fresh, revision: 8) == .cancelled)
precondition(decision(fresh, now: 500_000_000) == .cancelled)
precondition(decision(fresh) == .approved)
precondition(decision(fresh, origin: .fixture) == .simulated)
// Form navigation must go quiet for 300 ms after the most recent Tab release.
do {
    var review = PendingApproval(revision: 7, armedAt: 0, expires: 3_000_000_000)
    func sendTab(_ time: UInt64, down: Bool = true, repeatKey: Bool = false,
                 flags: CGEventFlags = []) -> ApprovalDecision {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: down)!
        event.timestamp = time
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
        return review.receive(event, now: 2_500_000_000, revision: 7, focused: true,
                              origin: .physical, held: false, inside: false, tag: tag)
    }
    precondition(sendTab(150_000_000) == .waiting)
    precondition(sendTab(230_000_000, down: false) == .waiting)
    precondition(sendTab(400_000_000) == .waiting)
    precondition(sendTab(480_000_000, down: false) == .waiting)
    precondition(sendTab(779_999_999) == .waiting)
    precondition(sendTab(780_000_000, down: false) == .waiting)
    precondition(sendTab(1_080_000_000, repeatKey: true) == .waiting)
    precondition(sendTab(780_000_000, down: false) == .waiting) // replay cannot clear the hold
    precondition(sendTab(1_380_000_000) == .waiting)
    precondition(sendTab(1_400_000_000, down: false) == .waiting)
    precondition(sendTab(1_700_000_000, flags: .maskShift) == .waiting)
    precondition(sendTab(1_750_000_000, down: false) == .waiting)
    precondition(sendTab(2_050_000_000) == .approved)
}
// Only a trusted release can clear a Tab held across presentation.
let release = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: false)!
fresh.timestamp = 301_000_100
release.timestamp = 1_000_100
for origin in [GestureOrigin.unverified, .physical] {
    var held = PendingApproval(revision: 7, armedAt: 100, expires: 500_000_000, tabHeld: true)
    precondition(held.receive(release, now: 2_000_000, revision: 7, focused: true, origin: origin,
                              held: false, inside: false, tag: tag) == .waiting)
    let result = held.receive(fresh, now: 400_000_000, revision: 7, focused: true, origin: .physical,
                              held: false, inside: false, tag: tag)
    precondition(result == (origin == .physical ? .approved : .waiting))
}
var lostFocus = request
for focused in [false, true] {
    precondition(lostFocus.receive(fresh, now: 400_000_000, revision: 7, focused: focused, origin: .physical,
                                   held: false, inside: false, tag: tag) == .cancelled)
}
let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left)!
up.timestamp = 320_000_000
down.flags = []
up.flags = []
down.setIntegerValueField(.mouseEventClickState, value: 1)
up.setIntegerValueField(.mouseEventClickState, value: 1)
precondition(decision(up) == .waiting)
var earlyClick = request
down.timestamp = 1_000_100
for event in [down, up] {
    precondition(earlyClick.receive(event, now: 400_000_000, revision: 7, focused: true,
                                    origin: .physical, held: false, inside: true, tag: tag) == .waiting)
}
down.timestamp = 310_000_000
for accepted in [true, false] {
    var pending = request
    @MainActor func input(_ event: CGEvent, inside: Bool = true) -> ApprovalDecision {
        pending.receive(event, now: 400_000_000, revision: 7, focused: true,
                        origin: .physical, held: false, inside: inside, tag: tag)
    }
    precondition(input(down) == .waiting)
    precondition(input(up, inside: accepted) == (accepted ? .approved : .waiting))
    precondition(input(up) != .approved)
}
for origin in [GestureOrigin.fixture, .physical, .unverified] {
    var pending = request
    let first = pending.receive(down, now: 400_000_000, revision: 7, focused: true, origin: origin,
                                held: false, inside: true, tag: tag)
    precondition(first == .waiting)
    let result = pending.receive(up, now: 400_000_000, revision: 7, focused: true, origin: .fixture,
                                 held: false, inside: true, tag: tag)
    precondition(result == (origin == .fixture ? .simulated : .waiting))
}
fresh.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
precondition(decision(fresh) == .waiting)
SyntheticEventTagging.tag(down, magicTag: tag)
var syntheticClick = request
for event in [down, up] {
    precondition(syntheticClick.receive(event, now: 400_000_000, revision: 7, focused: true, origin: .physical,
                                        held: false, inside: true, tag: tag) == .waiting)
}
print("All FreeDiveMacCore invariant checks passed.")
