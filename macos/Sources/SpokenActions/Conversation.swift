import AppKit
import FreeDiveMacCore

func normalized(_ text: String) -> String {
    text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
}

struct Message: Equatable, Codable {
    let thread: String
    let body: String
}

// These controls are never attached to a window. Dispatch their target-actions directly.
@MainActor
final class Conversation: NSObject {
    let root = NSStackView()
    let header = NSTextField(labelWithString: "")
    let editor = NSTextField()
    let history = NSTextField(labelWithString: "")
    private(set) var revision = 0
    private(set) var sends = 0

    init(names: [String]) {
        super.init()
        root.orientation = .vertical
        let contacts = NSStackView()
        for name in names {
            contacts.addArrangedSubview(NSButton(title: name, target: self, action: #selector(selectThread)))
        }
        editor.placeholderString = "Message"
        editor.target = self
        editor.action = #selector(edited)
        for view in [contacts, header, history, editor,
                     NSButton(title: "Send", target: self, action: #selector(simulateSend))] {
            root.addArrangedSubview(view)
        }
    }

    @objc private func selectThread(_ sender: NSButton) {
        header.stringValue = sender.title
        editor.stringValue = ""
        revision += 1
    }

    @objc private func edited() { revision += 1 }

    @objc private func simulateSend() {
        history.stringValue = "\(header.stringValue) — \(editor.stringValue)"
        editor.stringValue = ""
        sends += 1
        revision += 1
    }

    func resolve<T: NSControl>(_ name: String, as type: T.Type) -> T? {
        func matches(_ node: NSView) -> [T] {
            guard !node.isHidden else { return [] }
            if let control = node as? T {
                let label = (control as? NSButton)?.title ?? (control as? NSTextField)?.placeholderString
                return control.isEnabled && control.target === self && normalized(label ?? "") == name
                    ? [control] : []
            }
            return node.subviews.flatMap(matches)
        }
        let candidates = matches(root)
        return candidates.count == 1 ? candidates.first : nil
    }

    var current: Message {
        Message(thread: normalized(header.stringValue), body: editor.stringValue)
    }

    func open(_ name: String) -> Bool {
        guard name != "send", let button = resolve(name, as: NSButton.self),
              button.sendAction(button.action, to: button.target) else { return false }
        return current == Message(thread: name, body: "")
    }

    func stage(_ message: Message) -> Bool {
        guard let field = resolve("message", as: NSTextField.self), open(message.thread) else { return false }
        field.stringValue = message.body
        return field.sendAction(field.action, to: field.target) && current == message
    }
}

enum Outcome: String, Codable {
    case drafted, reviewing, cancelled, stale, simulated, withheld, wrong
}

@MainActor
final class Driver {
    let ui: Conversation
    private var pending: (id: UUID, message: Message, revision: Int, gate: PendingApproval)?

    init(_ ui: Conversation) { self.ui = ui }

    func invalidate() { pending = nil }

    static func parse(_ transcript: String, scope: String) -> Message? {
        let prefix: String
        switch scope {
        case "prepare": prefix = "draft a message to "
        case "review": prefix = "send a message to "
        default: return nil
        }
        // Normalize the command, never the payload. Repeated separators
        // or an empty body need clarification before touching the editor.
        guard let separator = transcript.range(of: " saying ", options: .caseInsensitive)
        else { return nil }
        let address = normalized(String(transcript[..<separator.lowerBound]))
        let body = String(transcript[separator.upperBound...])
        guard address.hasPrefix(prefix),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !normalized(body).split(separator: " ").contains("saying")
        else { return nil }
        return Message(thread: String(address.dropFirst(prefix.count)), body: body)
    }

    func apply(_ transcript: String, scope: String) -> Outcome {
        invalidate()
        let command = normalized(transcript)
        if scope == "cancel" && command == "cancel" { return .cancelled }
        guard let message = Self.parse(transcript, scope: scope) else { return .withheld }
        guard ui.stage(message) else { return .withheld }
        guard scope == "review" else { return .drafted }
        let now = DispatchTime.now().uptimeNanoseconds
        pending = (UUID(), message, ui.revision, PendingApproval(revision: ui.revision, armedAt: now,
                                                        expires: now + 5_000_000_000))
        return .reviewing
    }

    func revalidate() -> Bool {
        guard let pending, pending.revision == ui.revision, pending.message == ui.current,
              ui.resolve("send", as: NSButton.self) != nil else {
            invalidate()
            return false
        }
        return true
    }

    func simulateApproval(onWait: () -> Void = {}) async throws -> Outcome {
        guard revalidate(), var ticket = pending else { return .stale }
        // A replacement gets its own ticket even for identical text. An older
        // waiter must neither consume nor cancel that replacement.
        onWait()
        do {
            try await Task.sleep(for: .milliseconds(310))
            try Task.checkCancellation()
        } catch {
            if pending?.id == ticket.id { invalidate() }
            throw error
        }
        guard pending?.id == ticket.id, revalidate() else { return .stale }
        invalidate()
        guard ticket.gate.simulate(now: now(), revision: ui.revision) == .simulated,
              let send = ui.resolve("send", as: NSButton.self),
              send.sendAction(send.action, to: send.target) else { return .withheld }
        return .simulated
    }
}
