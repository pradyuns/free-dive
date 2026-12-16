import AppKit

/// No microphone, Accessibility or AppKit sharing. This only feeds synthetic
/// samples to the same recording, release, recognition and routing path.
@MainActor
func checkVoiceRoutes(_ bridge: String, directory: URL) async throws {
    let events = directory.appendingPathComponent("voice-test.jsonl")
    let pilot = try Pilot(path: bridge, log: events, handoff: ComposeHandoff { _ in
        preconditionFailure("Speech opened an external composer")
    })
    defer { pilot.shutdown() }
    pilot.createDocument = { _, _ in preconditionFailure("Speech created a document") }

    // Release during permission/initialization must retire that recording
    // even if our fixture is already queued to begin on the main actor.
    pilot.listen(shortcut: true) { _ in preconditionFailure("Released before start") }
    let old = pilot.turn
    pilot.endShortcut()
    await Task.yield()
    guard !pilot.busy, !pilot.listening, old != pilot.turn else { throw Failure("Early release did not stop") }
    let surface = TestSurface()
    func settle() async throws {
        let limit = ContinuousClock.now + .seconds(6)
        while pilot.busy && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        guard !pilot.busy else { throw Failure("Voice test did not settle") }
    }

    func play(_ request: String, index: Int, auto: Bool, shortcut: Bool = false, cancel: Bool = false) async throws {
        let clip = try DictationClip(request, directory: directory, index: index)
        pilot.automaticFinish = auto
        var captured: Microphone?
        pilot.listen(shortcut: shortcut, replay: { mic in captured = mic })
        let limit = ContinuousClock.now + .seconds(5)
        while captured == nil && pilot.busy && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let mic = captured, pilot.listening else { throw Failure("Voice fixture did not start") }
        pilot.finishIfCurrent(old)
        guard pilot.listening else { throw Failure("Stale endpoint stopped current speech") }
        let audio = Array(clip.samples.prefix(Int(clip.endNs / 62_500)))
        let samples = audio + (auto && !shortcut ? Array(repeating: Int16(0), count: 32_000) : [])
        let origin = ContinuousClock.now
        for offset in stride(from: 0, to: samples.count, by: 511) {
            let end = min(offset + 511, samples.count)
            try await Task.sleep(until: origin + .nanoseconds(end * 62_500), clock: .continuous)
            if !pilot.listening { break }
            mic.replay(Array(samples[offset..<end]), offset: offset)
        }
        if cancel {
            pilot.resignFocus()
            pilot.endShortcut()
            try await Task.sleep(for: .milliseconds(80))
        } else if shortcut {
            pilot.endShortcut()
            pilot.endShortcut()
        } else if !auto {
            pilot.finish()
            pilot.finish()
        }
        try await settle()
        print("Voice fixture", index, "end to settled ms",
              Double((origin + .nanoseconds(audio.count * 62_500)).duration(to: .now).components.seconds) * 1000
              + Double((origin + .nanoseconds(audio.count * 62_500)).duration(to: .now).components.attoseconds) / 1e15)
    }

    try await play("Create a note saying pick up coffee", index: 10, auto: true, shortcut: true)
    guard pilot.target == .notes, pilot.createsNew, pilot.pendingText == "pick up coffee" else {
        throw Failure("Press-to-talk note outcome mismatch")
    }
    guard let oldNote = pilot.reviewID else { throw Failure("Missing initial voice review") }
    try await play("Change it to hello world", index: 14, auto: false)
    pilot.insertDraft(oldNote)
    guard pilot.target == .notes, pilot.createsNew, pilot.reviewID != nil, pilot.reviewID != oldNote,
          pilot.pendingText == "hello world" else { throw Failure("Spoken note correction failed") }
    pilot.stop()
    try await play("Make a document saying hello world", index: 11, auto: false)
    guard pilot.target == .textEdit, pilot.createsNew, pilot.pendingText == "hello world" else {
        throw Failure("Manual document outcome mismatch")
    }
    pilot.stop()
    pilot.attach(surface, state: await surface.inspect(), kind: .textEdit)
    try await play("Scroll down", index: 12, auto: true)
    guard pilot.proposal == "scroll down", await surface.actions.isEmpty else {
        throw Failure("A pause may propose a scroll but cannot execute it")
    }
    pilot.useProposal(pilot.proposalID)
    try await settle()
    guard await surface.actions == [.down] else { throw Failure("Explicit continuation did not navigate") }
    try await play("Scroll up", index: 13, auto: false, shortcut: true, cancel: true)
    guard await surface.actions == [.down], !pilot.hasPendingWork else { throw Failure("Focus change failed to abort") }
    let data = try String(contentsOf: events, encoding: .utf8)
    guard data.contains("autoEndpoint"), data.contains("shortcutRelease"), data.contains("shortcutAbandoned"),
          data.contains("reviewInvalidated"), data.contains("editedDraft"),
          data.contains("actionComplete"), !data.contains("coffee"), !data.contains("hello world"),
          !data.contains("scroll down"), !data.contains("Untitled"), pilot.sendCount == 0 else {
        throw Failure("Voice diagnostics violated their contract")
    }
    print("Voice routing, press and release, pause review, focus cancellation and redaction passed")
}
