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
        window.delegate = nil
        if self == .check {
            checkInput(window)
            return
        }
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
    var denied = 0
    for reason in ["held", "repeat", "tagged", "unverified", "voice", "focus", "timeout", "edit", "takeover", "cancel"] {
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
        precondition(!session.tab(event, context: reason == "edit" ? changed : original,
                                  focused: reason != "focus", verified: reason != "unverified" && reason != "voice",
                                  now: reason == "timeout" ? 100 + InputSession.lifetimeNS : 102))
        if ["focus", "timeout", "edit", "takeover", "cancel"].contains(reason) {
            precondition(!session.tab(tab, context: original, focused: true, verified: true, now: 103))
        }
        denied += 1
    }

    var session = InputSession()
    var falseInterruptions = 0
    for (point, pointing) in [(CGPoint.zero, false), (CGPoint(x: 3, y: 2), false),
                              (CGPoint(x: 140, y: 40), true)] {
        _ = session.motion(point, pointing: pointing, context: original)
        if !session.canDispatch { falseInterruptions += 1 }
    }
    session.startDrag(at: .zero)
    let release = session.motion(CGPoint(x: 22, y: 0), pointing: false, context: original)
    precondition(release && !session.dragging && !session.canDispatch)
    precondition(!session.interrupt(.takeover, context: original))
    session.resume(observation: original, capturedAt: 0, explicit: true, reversible: true)
    precondition(!session.canDispatch)
    session.resume(observation: nil, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: false, reversible: true)
    session.resume(observation: changed, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: false, reversible: true)
    session.resume(observation: original, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: true, reversible: false)
    precondition(!session.canDispatch)
    session.resume(observation: original, capturedAt: DispatchTime.now().uptimeNanoseconds, explicit: false, reversible: true)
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
    let summary: [String: Any] = ["physicalOriginVerified": false, "falseInterruptions": falseInterruptions,
                                  "dragReleases": release ? 1 : 0, "deniedCases": denied]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: summary), as: UTF8.self))
}
