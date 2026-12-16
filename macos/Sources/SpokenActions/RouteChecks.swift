import AppKit

@MainActor
private final class CheckedComposer: ComposeService {
    var recipients: [String]?
    var calls: [([String], String)] = []
    func canPerform(withItems items: [Any]?) -> Bool { items?.count == 1 && items?.first is String }
    func perform(withItems items: [Any]) {
        calls.append((recipients ?? [], items.first as? String ?? ""))
    }
}

@MainActor
func checkUnifiedRequests(_ path: String) async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let composer = CheckedComposer()
    var services: [NSSharingService.Name] = []
    let model = try Pilot(path: path, log: log, handoff: ComposeHandoff { name in
        services.append(name)
        return composer
    })
    defer {
        model.shutdown()
        try? FileManager.default.removeItem(at: log)
    }
    var creations: [(PilotTarget, String)] = []
    model.createDocument = { kind, text in
        creations.append((kind, text))
        return .verified
    }
    func request(_ text: String) async throws {
        try await Task.sleep(for: .milliseconds(3))
        model.command = text
        model.submit()
    }
    // The body of an explicit draft is data, even when the user describes
    // a future task. Nothing here can give a draft permission to execute.
    for body in ["buy milk", "send the invoice to Sam", "cancel my dentist appointment",
                 "stop by the store", "call me tomorrow", "send it to Alex saying hello",
                 "I can't wait", "see you at the bus stop", "please don't stop", "we should wait"] {
        try await request("Create a note saying " + body)
        guard model.target == .notes, model.createsNew, model.pendingText.utf8.elementsEqual(body.utf8),
              model.reviewID != nil, creations.isEmpty, composer.calls.isEmpty, model.sendCount == 0 else {
            throw Failure("Literal note payload was interpreted as an instruction: \(body)")
        }
        model.stop()
    }
    try await request("Email alex@example.com saying can you send the report")
    guard model.draft?.body == "can you send the report", model.draft?.recipient == "alex@example.com",
          model.sendCount == 0, services.isEmpty else { throw Failure("Inert email body changed scope") }
    model.stop()
    for held in ["Don't create a note saying x", "Create a note saying hello no cancel",
                 "Write a note saying hello, scratch that", "Create a note saying hi. Actually, never mind.",
                 "Email alex@example.com saying call me wait cancel that", "Maybe make a document saying x"] {
        try await request(held)
        guard !model.hasPendingWork, model.reviewID == nil, creations.isEmpty, composer.calls.isEmpty else {
            throw Failure("A cancelled or negated request reached review")
        }
        model.stop()
    }
    for requestText in ["Please create a note saying try this", "Take a note saying try this",
                        "Write a note that says try this", "Please make a new note saying try this"] {
        try await request(requestText)
        guard model.target == .notes, model.pendingText == "try this", creations.isEmpty
        else { throw Failure("A natural draft failed to reach review") }
        model.stop()
    }
    guard LocalRequest.parse("Scroll down and scroll up", target: .textEdit, connected: true)
            == .navigation(.textEdit, [.down, .up]) else { throw Failure("Paired scroll not recognized") }
    for value in ["Scroll down and send this", "Scroll down and no scroll up", "Scroll down and then stop",
                  "Scroll down in Safari and scroll up in TextEdit", "Please don't create a note saying hi"] {
        if case .navigation = LocalRequest.parse(value, target: .home, connected: false) {
            throw Failure("Mixed instruction became a command")
        }
    }
    try await request("Create a note saying Pick up bread")
    guard model.target == .notes, model.createsNew, model.pendingText == "Pick up bread",
          creations.isEmpty else { throw Failure("A first request must reach a Notes preview without any target selection") }
    guard let stale = model.reviewID else { throw Failure("Missing note identity") }
    model.replaceCommand("Change it to ")
    model.insertDraft(stale)
    guard model.reviewID == nil, creations.isEmpty else { throw Failure("Editing kept the old approval") }
    model.replaceCommand("Change it to buy milk 👩‍💻")
    try await Task.sleep(for: .milliseconds(3))
    model.submit()
    guard let changed = model.reviewID, changed != stale, model.createsNew, model.target == .notes,
          model.pendingText == "buy milk 👩‍💻", creations.isEmpty else { throw Failure("Note correction lost its destination or text") }
    model.insertDraft(stale)
    try await request("Actually, make it  hello  ")
    guard model.reviewID != nil, model.reviewID != changed, model.pendingText == " hello  ",
          creations.isEmpty else { throw Failure("Correction did not preserve exact spacing") }
    model.replaceCommand("Change it to something else")
    model.resignFocus()
    model.submit()
    guard model.reviewID == nil, !model.hasPendingWork, creations.isEmpty else { throw Failure("Correction survived loss of focus") }
    try await request("Create a note saying first draft")
    try await request("Change it to something else, never mind")
    guard !model.hasPendingWork, creations.isEmpty else { throw Failure("Withdrawn edit was staged") }
    model.stop()
    model.insertDraft(stale)
    guard creations.isEmpty else { throw Failure("A cancelled note was created") }
    try await request("Make a new document that says Meet me here")
    guard model.target == .textEdit, model.createsNew, model.pendingText == "Meet me here",
          creations.isEmpty else { throw Failure("Explicit document must replace the note target, never append") }
    model.insertDraft(stale)
    guard let current = model.reviewID, current != stale, creations.isEmpty else { throw Failure("Stale approval transfer") }
    model.insertDraft(current)
    model.insertDraft(current)
    try await Task.sleep(for: .milliseconds(20))
    guard creations.count == 1, creations.first?.0 == .textEdit, creations.first?.1 == "Meet me here" else {
        throw Failure("One document at the wrong destination or duplicated")
    }

    let body = "Hello 👩‍💻"
    let email = "Email alex@example.com saying " + body
    try await request(email)
    guard let first = model.draft, model.target == .compose, first.body.utf8.elementsEqual(body.utf8),
          first.recipient == "alex@example.com", services.isEmpty else { throw Failure("Incorrect email preview") }
    model.replaceCommand("") // A SwiftUI no-op write on losing first responder.
    guard model.draft == first else { throw Failure("No-op field update discarded review") }
    model.editRequest()
    guard model.command == email, model.draft == nil else { throw Failure("Edit did not revoke draft") }
    try await request(email)
    guard let second = model.draft, second.id != first.id else { throw Failure("Identical replacement must have a fresh id") }
    model.openComposer(first.id)
    guard model.draft == second, composer.calls.isEmpty else { throw Failure("Old click transferred to replacement") }
    model.openComposer(second.id)
    model.openComposer(second.id)
    guard services == [.composeEmail], composer.calls.count == 1, composer.calls[0].0 == [first.recipient],
          composer.calls[0].1.utf8.elementsEqual(body.utf8), model.draft == nil else { throw Failure("Expected one exact email request") }
    let sms = "Message +12025550124 saying All set"
    try await request(sms)
    guard let pending = model.draft else { throw Failure("Message missing") }
    model.resignFocus()
    model.openComposer(pending.id)
    guard composer.calls.count == 1, model.draft == nil else { throw Failure("Lost focus with active composer") }
    try await request(sms)
    guard let ready = model.draft else { throw Failure("Expected message request") }
    model.openComposer(ready.id)
    guard services == [.composeEmail, .composeMessage], composer.calls.count == 2,
          composer.calls[1].0 == ["+12025550124"], composer.calls[1].1 == "All set" else {
        throw Failure("Unexpected message payload")
    }
    try await request("Email Alice saying " + body)
    guard let address = model.awaitingRecipient, address.name == "Alice",
          address.body.utf8.elementsEqual(body.utf8), address.channel == .email, model.draft == nil else {
        throw Failure("A name needs an exact address before review")
    }
    model.resolveRecipient(address.id, literal: "alex@example.com,other@example.com")
    guard model.draft == nil, model.awaitingRecipient == address else { throw Failure("Allowed multiple recipients") }
    model.resolveRecipient(address.id, literal: "alex@example.com")
    guard let resolved = model.draft, resolved.recipient == "alex@example.com", resolved.id != address.id,
          resolved.body.utf8.elementsEqual(body.utf8), model.awaitingRecipient == nil else {
        throw Failure("Resolution lost the original text or recipient")
    }
    model.resolveRecipient(address.id, literal: "other@example.com")
    guard model.draft == resolved else { throw Failure("Consumed address prompt changed the draft") }
    try await request("Change the recipient to other@example.com")
    model.openComposer(resolved.id)
    guard let revised = model.draft, revised.recipient == "other@example.com", revised.id != resolved.id,
          revised.body.utf8.elementsEqual(body.utf8), composer.calls.count == 2 else { throw Failure("Stale draft opened") }
    try await request("Change it to \u{301}I can't wait")
    model.openComposer(revised.id)
    guard let last = model.draft, last.body.utf8.elementsEqual("\u{301}I can't wait".utf8),
          last.recipient == "other@example.com", last.id != revised.id else { throw Failure("Edit changed recipient or normalized body") }
    model.editRequest()
    guard model.command.utf8.elementsEqual("Email other@example.com saying \u{301}I can't wait".utf8) else {
        throw Failure("Edit restored the wrong version")
    }
    try await request("Text Alice saying hello")
    guard let phone = model.awaitingRecipient else { throw Failure("Phone prompt missing") }
    model.stop()
    model.resolveRecipient(phone.id, literal: "+12025550124")
    guard model.draft == nil, !model.hasPendingWork else { throw Failure("Cancelled prompt used") }
    try await request("Message Alice saying hello")
    try await request("Change it to call me tomorrow")
    guard let currentPhone = model.awaitingRecipient, currentPhone.id != phone.id else { throw Failure("Prompt edit failed") }
    model.resolveRecipient(phone.id, literal: "+12025550123")
    model.resolveRecipient(currentPhone.id, literal: "+1-202-555-0124")
    guard model.draft?.recipient == "+12025550124", model.draft?.body == "call me tomorrow" else { throw Failure("Wrong phone") }
    model.resignFocus()
    let expired = DraftRevision(request: .compose(resolved), expires: .now)
    guard case .clarify = DraftRevision.parse("Change it to hi", prior: expired),
          composer.calls.count == 2, services.count == 2 else { throw Failure("Expired draft or unauthorized handoff") }
    for invalid in ["Email Alice and Bob saying hi", "No, email alex@example.com saying hello", "Message +12025550124 saying hi no cancel",
                    "Email alex@example.com saying hi\nBcc: extra@example.com", "Email alex@example.com saying ",
                    "Message +12025550124 and +12025550125 saying hi", "Email alex@example.com saying hi\u{202e}test"] {
        try await request(invalid)
        guard model.draft == nil, !model.hasPendingWork, composer.calls.count == 2, model.sendCount == 0 else {
            throw Failure("A malformed, ambiguous or retracted message reached review")
        }
    }
    // Reversible speech only. No unapproved mail/message handoff or actions.
    let linked = TestSurface()
    model.choose(.home)
    try await request("Go to the next tab in Safari")
    guard model.target == .safari, model.proposal == "next tab", model.connection == nil else {
        throw Failure("Targeted navigation skipped connection")
    }
    model.attach(linked, state: await linked.inspect(), kind: .safari)
    // A second human request must be later than the original millisecond.
    try await Task.sleep(for: .milliseconds(3))
    model.useProposal(model.proposalID)
    try await Task.sleep(for: .milliseconds(30))
    guard await linked.actions == [.next] else { throw Failure("Canonical navigation failed") }
    try await request("Please scroll down twice in Safari")
    try await Task.sleep(for: .milliseconds(30))
    guard await linked.actions == [.next, .down, .down] else { throw Failure("Navigation count mismatch") }
    for invalid in ["Don't scroll up", "scroll down twice then scroll up twice then scroll down",
                    "Go to the next tap", "scroll down then no", "maybe scroll down in Safari"] {
        try await request(invalid)
        guard await linked.actions == [.next, .down, .down], model.proposal.isEmpty else {
            throw Failure("Invalid phrase advanced navigation")
        }
    }
    for stop in ["cancel that", "Stop!", "never mind"] {
        let probe = TestSurface()
        model.attach(probe, state: await probe.inspect(), kind: .safari)
        try await request("Scroll down")
        try await Task.sleep(for: .milliseconds(25))
        try await request(stop)
        guard await probe.actions == [.down], !model.hasPendingWork else { throw Failure("Stop did work") }
        try await request("Scroll up")
        try await Task.sleep(for: .milliseconds(25))
        guard await probe.actions == [.down, .up] else { throw Failure("Stop latched into the next request: \(stop)") }
    }
    let logData = try String(contentsOf: log, encoding: .utf8).lowercased()
    for secret in ["alex", "@", "+1202", "bread", "meet me", "all set", "hello", "👩", "untitled"] {
        guard !logData.contains(secret) else { throw Failure("Unexpected draft content in log") }
    }
    print("Home routing, scope changes, stale approvals, exact unsent handoff and safety checks passed")
}
