import Carbon
import Foundation

@MainActor
func checkSetup() {
    let suite = "SetupDemoTests." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let session = Setup(store: store)
    precondition(session.settings && !session.running && !session.voice)
    precondition(session.surface == .setup)
    session.press()
    session.grantRequired()
    session.save()
    session.press() // repeat from the blocked hold
    precondition(!session.running && !session.available.contains(.microphone))
    session.release()
    session.press()
    precondition(session.mode == .quick && !session.microphoneOn && session.scope == .mail)
    session.press()
    session.release()
    precondition(!session.running)
    session.start()
    let first = session.id
    session.press()
    session.release()
    precondition(session.mode == .continuous && session.id == first)
    session.focus(.notes)
    precondition(session.scope == .notes && session.mode == .continuous && session.id != first)
    session.stop()
    session.openSettings()
    session.setVoice(true)
    precondition(!session.running && session.missing == [.microphone])
    session.grantRequired()
    precondition(session.disclosure.contains("audio"))
    session.choose(.relay)
    precondition(session.disclosure.contains("transcript") && !session.disclosure.contains("audio"))
    session.save()
    session.start()
    precondition(session.microphoneOn)
    let reopened = Setup(store: store)
    precondition(!reopened.running && !reopened.settings && reopened.voice && reopened.provider == .relay)
    precondition(reopened.surface == .launcher)
    reopened.openSettings()
    reopened.setVoice(false)
    reopened.cancelSettings()
    precondition(reopened.surface == .launcher && reopened.voice)
    reopened.start()
    precondition(reopened.surface == .strip)
    reopened.stop()
    precondition(reopened.surface == .launcher)
    reopened.press()
    precondition(reopened.microphoneOn && reopened.surface == .strip)
    reopened.stop()
    reopened.press()
    precondition(!reopened.running)
    reopened.release()
    reopened.press()
    precondition(reopened.mode == .quick)
    reopened.release()
    session.receive(costMicros: 12500, session: session.id)
    precondition(session.cost == 12500)
    session.receive(costMicros: nil, session: session.id)
    precondition(session.cost == nil)
    for issue in Health.allCases {
        let old = session.id
        session.simulate(issue)
        precondition(session.surface == .recovery)
        precondition(!session.running && !session.microphoneOn && session.id != old)
        session.start()
        precondition(!session.running)
        session.clear(issue)
        precondition(!session.running && session.ready)
        session.start()
        precondition(session.running && session.id != old)
        session.receive(costMicros: 90000, session: old)
        precondition(session.cost == nil)
    }
    session.simulate(.monitor)
    session.simulate(.privacy)
    session.clear(.monitor)
    session.start()
    precondition(!session.running && session.issue == .privacy)
    session.clear(.privacy)
    precondition(!session.running)
    session.start()
    session.focus(nil)
    precondition(!session.running && !session.ready)
    session.focus(.mail)
    precondition(!session.running)
    session.start()
    session.stop()
    precondition(!session.running && session.cost == nil && !session.microphoneOn)
    print("One-time setup, shortcut, continuous use, scope, recovery and cost checks passed.")
}

/// Send Carbon notifications directly to this app. No system keyboard events.
@MainActor
func checkShortcut() {
    let state = Setup()
    state.grantRequired()
    state.save()
    let shortcut = Shortcut()
    guard shortcut.install(for: state) else {
        print("Shortcut unavailable. Check for a conflicting binding.")
        exit(1)
    }
    defer { shortcut.uninstall() }
    func notify(_ kind: Int) {
        var event: EventRef?
        precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind),
                                 GetCurrentEventTime(), 0, &event) == noErr)
        defer { ReleaseEvent(event) }
        var key = EventHotKeyID(signature: 0x4644444D, id: 1)
        precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &key) == noErr)
        precondition(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr)
    }
    notify(kEventHotKeyPressed)
    precondition(state.mode == .quick)
    notify(kEventHotKeyReleased)
    precondition(!state.running)
    state.start()
    notify(kEventHotKeyPressed)
    notify(kEventHotKeyReleased)
    precondition(state.mode == .continuous)
    state.stop()
    print("Registered shortcut and verified app-local Carbon press and release.")
}
