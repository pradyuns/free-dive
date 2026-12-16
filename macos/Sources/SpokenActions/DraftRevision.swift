import Foundation

/// Text retained for one follow-up in the same window. A revision can only
/// produce another review. It cannot reuse a ticket or dispatch an action.
struct DraftRevision {
    let request: LocalRequest
    let expires: ContinuousClock.Instant

    var editableText: String? {
        switch request {
        case .create(let kind, let body): (kind == .notes ? "Create a note saying " : "Create a document saying ") + body
        case .insert(let body): "Draft text " + body
        case .compose(let draft):
            (draft.channel == .email ? "Email " : "Message ") + draft.recipient + " saying " + draft.body
        case .recipient(let pending):
            (pending.channel == .email ? "Email " : "Message ") + pending.name + " saying " + pending.body
        default: nil
        }
    }

    // Deliberately anchored. A phrase like "change it to" inside a body is data.
    static func parse(_ text: String, prior: Self?, now: ContinuousClock.Instant = .now) -> LocalRequest? {
        let source = text as NSString
        let head = source.range(
            of: #"(?i)\A(?:please )?(?:actually,? )?(?:change (?:it|the text|the message|the recipient|the address|the number) to|make it)(?: |\z)"#,
            options: .regularExpression)
        guard head.location == 0, source.substring(with: head).utf8.allSatisfy({ $0 < 128 }) else { return nil }
        guard let prior, now < prior.expires else { return .clarify("Start a new draft before making a correction.") }
        let text = source.substring(from: NSMaxRange(head))
        guard LocalRequest.accepts(text), !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .clarify("Give the new text in one short request.")
        }
        if LocalRequest.withdrew(text) { return .cancel }
        let prefix = source.substring(with: head).lowercased()
        if ["the recipient", "the address", "the number"].contains(where: { prefix.contains($0) }) {
            let draft: ComposeDraft?
            switch prior.request {
            case .compose(let old): draft = old.replacingRecipient(text)
            case .recipient(let old): draft = old.resolving(text)
            default: draft = nil
            }
            guard let draft else { return .clarify("Use one email address or international number for a new draft.") }
            return .compose(draft)
        }
        switch prior.request {
        case .create(let kind, _) where kind == .textEdit || kind == .notes: return .create(kind, text)
        case .insert: return .insert(text)
        case .compose(let draft):
            if let revised = draft.replacingBody(text) { return .compose(revised) }
        case .recipient(let pending):
            if let revised = pending.replacingBody(text) { return .recipient(revised) }
        default: break
        }
        return .clarify("Start a new draft before making a correction.")
    }
}
