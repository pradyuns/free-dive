import Carbon
import Foundation

@MainActor
final class QuickShortcut {
    enum Failure: Error {
        case unavailable(OSStatus)
        case exhaustedIDs
    }

    typealias Cleanup = @MainActor @Sendable () -> Void
    typealias Register = @MainActor (EventHotKeyID) throws -> Cleanup

    private static let signature: OSType = 0x46445153 // FDQS
    private static var lastID: UInt32 = 0
    private static var handlers: [UInt32: @MainActor (Bool) -> Void] = [:]
    private let register: Register
    private var cleanup: Cleanup?
    private var held = false

    init() { register = Self.registerCarbon }
    init(register: @escaping Register) { self.register = register }

    func start(pressed: @escaping @MainActor () -> Void,
               released: @escaping @MainActor () -> Void) throws {
        stop()
        // Never reuse an ID, even after a failed registration or a change of owner.
        guard Self.lastID < .max else { throw Failure.exhaustedIDs }
        Self.lastID += 1
        let id = Self.lastID
        let unregister = try register(EventHotKeyID(signature: Self.signature, id: id))
        Self.handlers[id] = { [weak self] down in
            guard let self, held != down else { return }
            held = down
            if down { pressed() } else { released() }
        }
        cleanup = {
            Self.handlers[id] = nil
            unregister()
        }
    }

    func stop() {
        let cancel = cleanup
        cleanup = nil
        held = false
        cancel?()
    }

    deinit {
        if let cleanup { Task { @MainActor in cleanup() } }
    }

    static func dispatch(_ key: EventHotKeyID, kind: UInt32) -> OSStatus {
        guard key.signature == signature, let handle = handlers[key.id],
              kind == kEventHotKeyPressed || kind == kEventHotKeyReleased else {
            return OSStatus(eventNotHandledErr)
        }
        handle(kind == kEventHotKeyPressed)
        return noErr
    }

    private static func registerCarbon(_ key: EventHotKeyID) throws -> Cleanup {
        guard let target = GetApplicationEventTarget() else { throw Failure.unavailable(OSStatus(paramErr)) }
        var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        var handler: EventHandlerRef?
        let installed = InstallEventHandler(target, { _, event, _ in
            guard Thread.isMainThread, let event,
                  GetEventClass(event) == kEventClassKeyboard else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            let kind = GetEventKind(event)
            return MainActor.assumeIsolated { QuickShortcut.dispatch(key, kind: kind) }
        }, types.count, &types, nil, &handler)
        guard installed == noErr, let handler else { throw Failure.unavailable(installed) }

        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey),
                                         key, target, OptionBits(kEventHotKeyExclusive), &hotKey)
        guard status == noErr, let hotKey else {
            RemoveEventHandler(handler)
            throw Failure.unavailable(status)
        }
        return {
            UnregisterEventHotKey(hotKey)
            RemoveEventHandler(handler)
        }
    }
}
