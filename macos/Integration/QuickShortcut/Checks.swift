import Carbon

@MainActor
private final class MockRegistrar {
    var keys: [EventHotKeyID] = []
    var removed: [UInt32] = []
    var fail = false

    func register(_ key: EventHotKeyID) throws -> QuickShortcut.Cleanup {
        keys.append(key)
        if fail { throw QuickShortcut.Failure.unavailable(-1) }
        return { self.removed.append(key.id) }
    }
}

@main
struct Checks {
    @MainActor
    static func main() throws {
        let mock = MockRegistrar()
        let shortcut = QuickShortcut(register: mock.register)
        let down = UInt32(kEventHotKeyPressed)
        let up = UInt32(kEventHotKeyReleased)
        let ignored = OSStatus(eventNotHandledErr)
        let send = QuickShortcut.dispatch
        var log: [String] = []
        func start() throws {
            try shortcut.start(pressed: { log.append("press") }, released: { log.append("release") })
        }

        precondition(mock.keys.isEmpty)
        try start()
        let first = mock.keys[0]
        precondition(send(EventHotKeyID(signature: 0, id: first.id), down) == ignored)
        precondition(send(first, UInt32(kEventRawKeyDown)) == ignored)
        for kind in [up, down, down, up, up, down] {
            precondition(send(first, kind) == noErr)
        }
        precondition(log == ["press", "release", "press"])

        try start()
        let second = mock.keys[1]
        precondition(mock.removed == [first.id])
        precondition(send(first, down) == ignored)
        precondition(send(second, up) == noErr)
        precondition(send(second, down) == noErr)
        precondition(send(first, up) == ignored)
        precondition(send(second, down) == noErr)
        precondition(log == ["press", "release", "press", "press"])

        mock.fail = true
        do {
            try start()
            preconditionFailure("Registration failure must propagate")
        } catch QuickShortcut.Failure.unavailable(-1) {}
        let failed = mock.keys[2]
        precondition(send(second, up) == ignored && send(failed, down) == ignored)
        shortcut.stop()
        shortcut.stop()
        precondition(mock.removed == [first.id, second.id])

        mock.fail = false
        try shortcut.start(pressed: { [weak shortcut] in
            log.append("stop")
            shortcut?.stop()
        }, released: { preconditionFailure("Release after stop") })
        let last = mock.keys[3]
        precondition(send(last, down) == noErr)
        precondition(send(last, up) == ignored)
        shortcut.stop()
        precondition(mock.removed == [first.id, second.id, last.id])
        precondition(log == ["press", "release", "press", "press", "stop"])
        print("QuickShortcut mock checks passed")
    }
}
