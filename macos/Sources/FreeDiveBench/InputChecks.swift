import AppKit
import FreeDiveMacCore

enum InputProbeMode: String {
    case check = "--input-check"
    case live = "--input-live"
    case manual = "--input-manual"

    @MainActor
    func run(seed: UInt64) {
        let app = NSApplication.shared
        let window = BenchmarkWindow(seed: seed, voice: false)
        if self == .check {
            checkInput(window)
            return
        }
        window.delegate = nil
        if self == .manual {
            app.setActivationPolicy(.regular)
            app.finishLaunching()
        }
        if !LocalInputTap(window: window).run(manual: self == .manual) {
            FileHandle.standardError.write(Data("Input probe stopped. No global fallback or approval.\n".utf8))
            exit(1)
        }
    }
}

@MainActor
private func checkInput(_ window: BenchmarkWindow) {
    typealias Context = InputSession.Context
    let original = Context(window: window.windowNumber, intent: 1, target: .order, revision: 1)
    let changed = Context(window: window.windowNumber, intent: 1, target: .order, revision: 2)
    let tab = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true)!
    tab.flags = []
    tab.timestamp = 101
    let otherWindow = Context(window: original.window + 1, intent: 1, target: .order, revision: 1)
    let otherIntent = Context(window: original.window, intent: 2, target: .order, revision: 1)
    let mismatches = ["edit": changed, "window": otherWindow, "intent": otherIntent]
    var denied = [String]()
    for reason in ["held", "repeat", "tagged", "unverified", "voice", "focus", "timeout", "edit", "window", "intent", "takeover", "cancel"] {
        var session = InputSession()
        session.arm(original, at: 100, tabDown: reason == "held")
        let event = tab.copy()!
        if reason == "repeat" { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        if reason == "tagged" { SyntheticEventTagging.tag(event, magicTag: InputSession.tag) }
        if reason == "voice" {
            precondition(!session.interrupt(.spokenYes, context: original) && !session.canDispatch)
        }
        if reason == "takeover" { _ = session.interrupt(.takeover, context: original) }
        if reason == "cancel" { session.invalidate() }
        precondition(!session.tab(event, context: mismatches[reason] ?? original,
                                  focused: reason != "focus", verified: reason != "unverified" && reason != "voice",
                                  now: reason == "timeout" ? 100 + InputSession.lifetimeNS : 102))
        if ["focus", "timeout", "edit", "window", "intent", "takeover", "cancel"].contains(reason) {
            precondition(!session.tab(tab, context: original, focused: true, verified: true, now: 103))
        }
        denied.append(reason)
    }

    var expired = InputSession()
    precondition(expired.arm(original, at: 100, tabDown: false) == .armed)
    precondition(expired.arm(original, at: 99 + InputSession.lifetimeNS, tabDown: false) == .pending)
    precondition(expired.arm(original, at: 100 + InputSession.lifetimeNS, tabDown: false) == .armed)
    precondition(!expired.tab(tab, context: original, focused: true, verified: true,
                              now: 101 + InputSession.lifetimeNS))

    var session = InputSession()
    let ms: UInt64 = 1_000_000
    for i in 0...60 {
        _ = session.motion(CGPoint(x: i, y: 0), pointing: false, context: original, at: UInt64(i) * 1000 * ms)
        precondition(session.canDispatch)
    }
    _ = session.motion(CGPoint(x: 140, y: 40), pointing: true, context: original)
    precondition(session.canDispatch)
    var deliberate = InputSession()
    for i in 0...5 {
        _ = deliberate.motion(CGPoint(x: i * 4, y: 0), pointing: false, context: original, at: UInt64(i) * 20 * ms)
    }
    precondition(deliberate.mode == .yielded)

    session.startDrag(at: .zero)
    precondition(session.motion(CGPoint(x: 22, y: 0), pointing: false, context: original, at: ms))
    precondition(!session.dragging && !session.canDispatch)
    precondition(!session.motion(.zero, pointing: false, context: original, at: 250 * ms))
    func attempt(_ observation: Context?, _ time: UInt64, reversible: Bool = true) {
        session.resume(observation: observation, capturedAt: time * ms, explicit: false,
                       reversible: reversible, now: 1000 * ms)
        precondition(!session.canDispatch)
    }
    attempt(original, 301)
    precondition(!session.interrupt(.takeover, context: original, at: 500 * ms))
    attempt(original, 799)
    attempt(nil, 800)
    for mismatch in mismatches.values { attempt(mismatch, 800) }
    attempt(original, 800, reversible: false)
    attempt(original, 1001)
    session.resume(observation: original, capturedAt: 800 * ms, explicit: false, reversible: true, now: 1000 * ms)
    precondition(session.canDispatch)
    _ = session.interrupt(.wait, context: original)
    session.resume(observation: original, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: false, reversible: true)
    precondition(!session.canDispatch)
    session.resume(observation: original, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: true, reversible: true)
    precondition(session.canDispatch)
    for signal in [InputSession.Signal.stop, .escape] {
        var stopped = session
        _ = stopped.interrupt(signal, context: original)
        stopped.resume(observation: original, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: true, reversible: true)
        precondition(stopped.mode == .cancelled)
    }
    // A held Tab must be released by the operator before a fresh press.
    var held = InputSession()
    held.arm(original, at: 100, tabDown: true)
    let up = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: false)!
    up.timestamp = 101
    precondition(!held.tab(up, context: original, focused: true, verified: false, now: 102))
    precondition(!held.tab(tab, context: original, focused: true, verified: true, now: 102))
    precondition(!held.tab(up, context: original, focused: true, verified: true, now: 103))
    tab.timestamp = 104
    precondition(held.tab(tab, context: original, focused: true, verified: true, now: 104))
    window.checkFinalActions()
    let summary: [String: Any] = ["physicalOriginVerified": false, "deniedCases": denied]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: summary), as: UTF8.self))
}
