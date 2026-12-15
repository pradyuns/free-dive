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
