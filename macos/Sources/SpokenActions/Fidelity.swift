import AppKit

// The fixture grammar may normalize command words, never the payload.
@MainActor func checkMessageFidelity() async throws {
    let ui = Conversation(names: ["Alice", "Ben"])
    let driver = Driver(ui)
    let original = "Meet Jo at 3:30. Ref Ab-91, cost $5.25!"
    let draft = driver.apply("Draft a message to Alice saying " + original, scope: "prepare")
    guard draft == .drafted, ui.editor.stringValue == original, ui.header.stringValue == "Alice",
          ui.sends == 0, !driver.revalidate() else {
        throw Failure("draft changed during staging: \(ui.editor.stringValue)")
    }
    let text = "I'm at O’Hare. Gate A12, 5:05 PM ✈️"
    let review = driver.apply("Send a message to Ben saying " + text, scope: "review")
    guard review == .reviewing, ui.editor.stringValue == text, ui.sends == 0, driver.revalidate()
    else { throw Failure("approval did not bind exact message") }
    // Keep the same words, thread and revision. Punctuation alone changes the effect.
    ui.editor.stringValue = text.replacingOccurrences(of: "5:05", with: "5.05")
    guard try await driver.simulateApproval() == .stale, ui.sends == 0, !driver.revalidate()
    else { throw Failure("edited message escaped its approval") }
    for input in ["Send a message to Ben saying   ", "Send a message to Ben saying x saying y"] {
        let before = ui.revision
        guard driver.apply(input, scope: "review") == .withheld,
              ui.revision == before, !driver.revalidate() else { throw Failure("ambiguous body staged") }
    }
}

@MainActor func checkApprovalRaces() async throws {
    let ui = Conversation(names: ["Alice", "Ben"])
    let driver = Driver(ui)
    func armBen() throws {
        guard driver.apply("Send a message to Ben saying first", scope: "review") == .reviewing
        else { throw Failure("missing review") }
    }
    try armBen()
    let prior = try await driver.simulateApproval {
        _ = driver.apply("Send a message to Alice saying second", scope: "review")
    }
    guard prior == .stale, ui.sends == 0, driver.revalidate(),
          ui.current == Message(thread: "alice", body: "second")
    else { throw Failure("old approval transferred to replacement or invalidated it") }

    let cancelled = Task { @MainActor in
        try await driver.simulateApproval {
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    do {
        _ = try await cancelled.value
        throw Failure("cancelled wait returned normally")
    } catch is CancellationError {}
    guard !driver.revalidate(), ui.sends == 0 else { throw Failure("cancel left approval armed") }

    // Same recipient and payload still require a new approval.
    try armBen()
    let repeated = try await driver.simulateApproval {
        _ = driver.apply("Send a message to Ben saying first", scope: "review")
    }
    guard repeated == .stale, driver.revalidate(), ui.sends == 0,
          ui.current == Message(thread: "ben", body: "first")
    else { throw Failure("identical replacement inherited approval") }

    try armBen()
    let revision = ui.revision
    let edited = try await driver.simulateApproval { ui.editor.stringValue = "first!" }
    guard edited == .stale, ui.revision == revision, !driver.revalidate(), ui.sends == 0
    else { throw Failure("in-place edit during approval escaped readback") }

    try armBen()
    let switched = try await driver.simulateApproval { _ = ui.open("alice") }
    guard switched == .stale, ui.current.thread == "alice", !driver.revalidate(), ui.sends == 0
    else { throw Failure("thread switch during approval dispatched") }

    try armBen()
    guard let send = ui.resolve("send", as: NSButton.self) else { throw Failure("missing Send") }
    let hidden = try await driver.simulateApproval { send.isHidden = true }
    send.isHidden = false
    guard hidden == .stale, !driver.revalidate(), ui.sends == 0
    else { throw Failure("hidden Send retained approval") }

    for (text, scope) in [("cancel", "cancel"), ("uh", "unknown")] {
        try armBen()
        let result = try await driver.simulateApproval { _ = driver.apply(text, scope: scope) }
        guard result == .stale, !driver.revalidate(), ui.sends == 0
        else { throw Failure("interrupted review dispatched") }
    }

    try armBen()
    async let first = driver.simulateApproval()
    async let second = driver.simulateApproval()
    let results = try await [first, second]
    guard results.contains(.simulated), results.contains(.stale), ui.sends == 1,
          ui.history.stringValue == "Ben — first", !driver.revalidate()
    else { throw Failure("duplicate approval was not single use") }
}
