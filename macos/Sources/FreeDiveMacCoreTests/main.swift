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

print("All FreeDiveMacCore invariant checks passed.")

// Speech endpointing: recording follows the speaker, with 20 ms buffers from t = 0.
let ms: UInt64 = 1_000_000
// The recorder polls between buffers, so `firstStop` is the first buffer end at which it would stop.
var firstStop: UInt64?
@MainActor func feed(_ e: inout SpeechEndpointer, _ levels: [(Float, Int)], from start: UInt64 = 0) -> UInt64 {
    var t = start
    for (rms, count) in levels {
        for _ in 0..<count {
            e.push(rms: rms, startNs: t, endNs: t + 20 * ms)
            t += 20 * ms
            if firstStop == nil && e.shouldStop(nowNs: t) { firstStop = t }
        }
    }
    return t
}
@MainActor func fresh() -> SpeechEndpointer { firstStop = nil; return SpeechEndpointer(startNs: 0) }
let room: Float = 0.002, voice: Float = 0.05

// Words with short gaps and an 800 ms pause stay one command; it ends 1 s after the last word.
var e = SpeechEndpointer(startNs: 0)
var t = feed(&e, [(room, 25), (voice, 30), (room, 5), (voice, 30), (room, 40), (voice, 20)])
let lastWord = t
precondition(e.speechEndNs == lastWord)
t = feed(&e, [(room, 49)], from: t)
precondition(!e.shouldStop(nowNs: lastWord + 999 * ms))
precondition(e.shouldStop(nowNs: lastWord + 1000 * ms))

// A 20 ms click is not speech; with no speech the command gives up at 8 s, not before.
e = SpeechEndpointer(startNs: 0)
t = feed(&e, [(room, 50), (voice, 1), (room, 50)])
precondition(e.speechEndNs == nil && !e.shouldStop(nowNs: t))
precondition(!e.shouldStop(nowNs: 7_999 * ms) && e.shouldStop(nowNs: 8_000 * ms))

// Digital zeros never become the noise floor, so room noise after them is not speech.
e = SpeechEndpointer(startNs: 0)
_ = feed(&e, [(0, 10), (room, 50)])
precondition(e.speechEndNs == nil)

// Speaking from the first buffer, with or without a pause, is heard (PR #27 review, defect 2).
e = SpeechEndpointer(startNs: 0)
t = feed(&e, [(voice, 20), (room, 5), (voice, 10)])
precondition(e.speechEndNs == t)
e = fresh()
t = feed(&e, [(voice, 75)])
precondition(e.speechEndNs == 1_500 * ms)
_ = feed(&e, [(room, 100)], from: t)
precondition(firstStop == 2_500 * ms)

// One stray quiet buffer cannot latch the floor low and turn room noise into speech (defect 1).
e = fresh()
t = feed(&e, [(0.00001, 1), (room, 50), (voice, 100)])
precondition(e.speechEndNs == t)
_ = feed(&e, [(room, 100)], from: t)
precondition(firstStop == t + 1_000 * ms)
// Also a stray dip before louder room noise, and a fan starting after a very quiet second.
let noSpeech: [[(Float, Int)]] = [[(0.00001, 1), (room, 450)], [(0.00005, 1), (0.0025, 450)],
                                  [(0.00001, 1), (0.006, 450)], [(0.0002, 50), (room, 450)],
                                  // Room noise rising gradually past the absolute minimum.
                                  [(0.0005, 50), (0.001, 25), (room, 25), (0.003, 25), (0.0038, 25),
                                   (0.005, 25), (0.008, 400)]]
for levels in noSpeech {
    e = fresh()
    _ = feed(&e, levels)
    precondition(e.speechEndNs == nil && firstStop == 8_000 * ms)
}

// A click or key tap before the speaker starts does not end the recording early (defect 3).
let taps: [(Float, Int)] = [(room, 15), (0.03, 4), (room, 20), (0.03, 4), (room, 20), (0.03, 4), (room, 60)]
for pre: [(Float, Int)] in [[(room, 50), (voice, 4), (room, 75)], [(room, 15), (0.03, 5), (room, 60)], taps] {
    e = fresh()
    t = feed(&e, pre + [(voice, 100)])
    precondition(firstStop == nil && e.speechEndNs == t)
}

// Trough-modulated continuous speech (4.5 Hz syllables) never lets the floor climb into it, from
// the first buffer or after a room lead-in (PR #27 re-review).
func syllables(peak: Float, trough: Float, seconds: Double) -> [(Float, Int)] {
    (0..<Int(seconds * 50)).map { i in
        let phase = 2 * Double.pi * 4.5 * Double(i) * 0.02
        return (peak * (trough + (1 - trough) * Float(0.5 - 0.5 * cos(phase))), 1)
    }
}
for (peak, trough): (Float, Float) in [(0.03, 0.05), (0.03, 0.15), (0.05, 0.05), (0.06, 0.10)] {
    for lead in [0, 50] {
        e = fresh()
        t = feed(&e, [(room, lead)] + syllables(peak: peak, trough: trough, seconds: 5))
        precondition(firstStop == nil, "stopped mid-speech at peak \(peak), trough \(trough)")
        let end = e.speechEndNs!
        precondition(end + 250 * ms >= t)
        _ = feed(&e, [(room, 100)], from: t)
        precondition(firstStop == end + 1_000 * ms)
    }
}

// Continuous speech is cut at 20 s.
e = SpeechEndpointer(startNs: 0)
_ = feed(&e, [(room, 5), (voice, 1000)])
precondition(!e.shouldStop(nowNs: 19_999 * ms) && e.shouldStop(nowNs: 20_000 * ms))
print("SpeechEndpointer checks passed")
