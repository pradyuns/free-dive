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

print("All FreeDiveMacCore invariant checks passed.")
