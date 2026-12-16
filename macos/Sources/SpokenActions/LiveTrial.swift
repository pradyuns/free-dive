#if FD_LIVE_FIXTURES
import AppKit

/// Built only by the opt-in integration runner. A fresh instance is limited
/// to one fixed test string and can never remove an existing note or document.
@MainActor
final class LiveTrial {
    static var current: LiveTrial?
    let target: PilotTarget
    let tag: UUID
    private var consumed = false
    private var nextClip = 0
    let speechFile: URL?

    init(mode: String, tag: UUID) throws {
        speechFile = mode == "speech" ? FileManager.default.temporaryDirectory
            .appendingPathComponent("FreeDive-" + tag.uuidString + ".txt") : nil
        switch mode {
        case "note": target = .notes
        case "document", "speech": target = .textEdit
        default: throw Failure("Unsupported fixture")
        }
        self.tag = tag
    }

    /// Fixed audio only. The driver cannot feed arbitrary input to a real window.
    func play(_ model: Pilot) {
        guard speechFile != nil, nextClip < 2, model.target == .textEdit,
              model.connection != nil, !model.busy else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let clip = try DictationClip(nextClip == 0 ? "Scroll down" : "Scroll up",
                                         directory: directory, index: nextClip)
            nextClip += 1
            let samples = Array(clip.samples.prefix(Int(clip.endNs / 62_500)))
            model.listen(shortcut: true) { [weak model] microphone in
                guard let model else { return }
                let turn = model.turn
                Task {
                    let start = ContinuousClock.now
                    for i in stride(from: 0, to: samples.count, by: 511) {
                        let end = min(i + 511, samples.count)
                        try await Task.sleep(until: start + .nanoseconds(end * 62_500), clock: .continuous)
                        guard model.turn == turn, model.listening else { return }
                        microphone.replay(Array(samples[i..<end]), offset: i)
                    }
                    if model.turn == turn { model.endShortcut() }
                }
            }
        } catch { model.stop() }
    }

    func authorized() async -> Bool {
        let access = await PilotAccess.check()
        return (target == .notes ? access.notes : access.editor) == .ready
    }

    func configure(_ model: Pilot, window: NSWindow) {
        let testText = "Free Dive test " + tag.uuidString
        window.title = "Free Dive test " + tag.uuidString
        if speechFile != nil {
            model.choose(.textEdit)
            model.createDocument = { _, _ in .denied }
            return
        }
        model.command = (target == .notes ? "Create a note saying " : "Create a document saying ") + testText
        model.createDocument = { [weak self] kind, text in
            guard let self, !consumed, target == kind, text.utf8.elementsEqual(testText.utf8) else { return .uncertain }
            consumed = true
            guard let script = NewDocument.script(kind), await authorized(), !Task.isCancelled else { return .denied }
            // TextEdit is verified and cleaned externally by the AX runner.
            if kind == .textEdit { return await NewDocument.create(kind, text) }
            // Inject only a postcondition. The real helper, creation,
            // target, readback and exact-byte comparison stay in place.
            guard let instrumented = TrialCleanup.instrument(script) else { return .uncertain }
            return await Task.detached {
                NewDocument.run(instrumented, kind, text)
            }.value
        }
    }
}
#endif
