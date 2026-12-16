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
            let marker = "if actualText is missing value then return \"uncertain\""
            guard script.components(separatedBy: marker).count == 2 else { return .uncertain }
            let cleanup = Self.noteCleanup
            let instrumented = script.replacingOccurrences(of: marker, with: marker + "\n" + cleanup)
            return await Task.detached {
                NewDocument.run(instrumented, kind, text)
            }.value
        }
    }

    // No searching by name or "first item". The reference never leaves this
    // request. Abort if the content, destination or sharing state has changed.
    private static let noteCleanup = """
    with timeout of 10 seconds
        tell application id "com.apple.Notes"
            set fixtureID to get id of createdItem
            if shared of destinationFolder is not false then return "uncertain"
            if shared of createdItem is not false then return "uncertain"
            if password protected of createdItem is not false then return "uncertain"
            if (count attachments of createdItem) is not 0 then return "uncertain"
            if (id of container of createdItem) is not (id of destinationFolder) then return "uncertain"
            set freshText to get plaintext of createdItem
        end tell
        if ((id of (freshText as text)) as list) is not expectedIDs then return "uncertain"
        tell application id "com.apple.Notes"
            if id of createdItem is not fixtureID then return "uncertain"
            delete createdItem
            repeat 10 times
                if not (exists note id fixtureID of destinationFolder) then exit repeat
                delay 0.15
            end repeat
            if exists note id fixtureID of destinationFolder then return "uncertain"
        end tell
    end timeout
    """
}
#endif
