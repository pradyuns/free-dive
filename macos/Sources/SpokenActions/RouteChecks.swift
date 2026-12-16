import AppKit

@MainActor
func checkUnifiedRequests(_ path: String) async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = try Pilot(path: path, log: log)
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
    try await request("Create a note saying Pick up bread")
    guard model.target == .notes, model.createsNew, model.pendingText == "Pick up bread",
          creations.isEmpty else { throw Failure("A first request must reach a Notes preview without any target selection") }
    model.stop()
    model.insertDraft(model.reviewID ?? UUID())
    guard creations.isEmpty else { throw Failure("A cancelled note was created") }
    try await request("Make a new document that says Meet me here")
    guard model.target == .textEdit, model.createsNew, model.pendingText == "Meet me here",
          creations.isEmpty else { throw Failure("Explicit document must replace the note target, never append") }
    model.insertDraft(model.reviewID ?? UUID())
    model.insertDraft(model.reviewID ?? UUID())
    try await Task.sleep(for: .milliseconds(20))
    guard creations.count == 1, creations.first?.0 == .textEdit, creations.first?.1 == "Meet me here" else {
        throw Failure("One document at the wrong destination or duplicated")
    }
}
