import Foundation

@MainActor
func checkShortcutRouting(_ path: String) async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = try Pilot(path: path, log: log)
    defer {
        model.shutdown()
        try? FileManager.default.removeItem(at: log)
    }
    func settle() async throws {
        let end = ContinuousClock.now + .seconds(2)
        while model.busy && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        guard !model.busy else { throw Failure("Shortcut did not settle") }
        try await Task.sleep(for: .milliseconds(3))
    }
    let changed = ShortcutWindow(kind: .safari, surface: TestSurface(), restore: {}, stillFrontmost: { false })
    model.listen(shortcut: true, source: changed, replay: { _ in preconditionFailure("Lost shortcut origin before capture") })
    try await settle()
    guard !model.listening, model.connection == nil else { throw Failure("Lost origin started a recording") }
    let other = TestSurface()
    let original = TestSurface()
    var returns = 0
    let safari = ShortcutWindow(kind: .safari, surface: original, restore: { returns += 1 })
    model.attach(other, state: await other.inspect(), kind: .textEdit)
    try await settle()
    model.accept("Scroll down", for: model.turn, voice: true, origin: safari)
    try await settle()
    guard await other.actions.isEmpty, await original.actions == [.down], returns == 1,
          model.target == .safari else { throw Failure("Shortcut lost original window") }
    model.accept("Next tab", for: model.turn, voice: true, origin: safari)
    try await settle()
    guard model.proposal == "next tab", returns == 1, await original.actions == [.down]
    else { throw Failure("Spoken tab change bypassed preview") }
    let stale = model.proposalID
    model.stop()
    model.accept("Next tab", for: model.turn, voice: true, origin: safari)
    try await settle()
    model.useProposal(stale)
    try await settle()
    guard await original.actions == [.down], !model.proposal.isEmpty else {
        throw Failure("Old step approval transferred")
    }
    model.useProposal(model.proposalID)
    try await settle()
    guard await original.actions == [.down, .next], returns == 2 else { throw Failure("Shortcut review lost focus return") }
    for command in ["Scroll up", "Scroll up in TextEdit"] {
        let unavailable = ShortcutWindow(kind: nil, surface: nil, restore: { returns += 1 })
        model.accept(command, for: model.turn, voice: true, origin: unavailable)
        try await settle()
        guard await original.actions == [.down, .next], await other.actions.isEmpty, returns == 2,
              model.connection == nil else { throw Failure("Shortcut fell back to the previous app") }
        model.stop()
    }
    model.accept("Scroll down in TextEdit", for: model.turn, voice: true, origin: safari)
    try await settle()
    guard await original.actions == [.down, .next], returns == 2, model.connection == nil else {
        throw Failure("Mismatched shortcut destination was used")
    }
    model.stop()
    model.accept("Scroll up", for: model.turn, voice: true, origin: safari)
    model.resignFocus()
    try await settle()
    guard await original.actions == [.down, .next], returns == 2, !model.hasPendingWork else {
        throw Failure("Lost focus before attachment but still navigated")
    }
    print("Shortcut origin, cross-app refusal, approval identity, focus loss and return passed")
}
