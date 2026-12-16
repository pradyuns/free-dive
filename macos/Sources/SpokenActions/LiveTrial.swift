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

    init(mode: String, tag: UUID) throws {
        switch mode {
        case "note": target = .notes
        case "document": target = .textEdit
        default: throw Failure("Unsupported fixture")
        }
        self.tag = tag
    }

    func authorized() async -> Bool {
        let access = await PilotAccess.check()
        return (target == .notes ? access.notes : access.editor) == .ready
    }

    func configure(_ model: Pilot, window: NSWindow) {
        let testText = "Free Dive test " + tag.uuidString
        window.title = "Free Dive test " + tag.uuidString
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
