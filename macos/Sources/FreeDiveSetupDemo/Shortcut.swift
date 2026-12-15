import Carbon
import Foundation

/// Register only this chord. The demo never monitors arbitrary keystrokes.
@MainActor
final class Shortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func install(for session: Setup) -> Bool {
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let target = GetApplicationEventTarget()
        let callback: EventHandlerUPP = { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                key.signature == 0x4644444D, key.id == 1 else { return OSStatus(eventNotHandledErr) }
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated {
                let state = Unmanaged<Setup>.fromOpaque(context).takeUnretainedValue()
                if down { state.press() } else { state.release() }
            }
            return noErr
        }
        guard InstallEventHandler(target, callback, events.count, events,
                                  Unmanaged.passUnretained(session).toOpaque(), &handler) == noErr else { return false }
        let key = EventHotKeyID(signature: 0x4644444D, id: 1)
        guard RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), key,
                                  target, 0, &hotKey) == noErr else { uninstall(); return false }
        return true
    }

    func uninstall() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
    }
}
