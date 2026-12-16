import Foundation

/// Only accept a whole command. The selected window, sample conversation and
/// reviewed destination cannot be changed by a phrase inside the payload.
enum LocalRequest: Equatable {
    case create(PilotTarget, String)
    case insert(String)
    case compose(ComposeDraft)
    case recipient(ComposeRecipientRequest)
    case navigation(PilotTarget?, [DesktopStep])
    case clarify(String)
    case cancel
    case other

    static func accepts(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 1024 else { return false }
        return text.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0x200C, 0x200D: return true
            case 0x2028, 0x2029: return false
            default: return !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
            }
        }
    }

    // Distinguish "cancel my dentist appointment" (literal draft) from
    // a trailing withdrawal of the current request. Never send payload text
    // back into the authorization grammar.
    static func withdrew(_ body: String) -> Bool {
        let words = body.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let withdrawals = ["never mind", "nevermind", "cancel", "cancel it", "cancel that", "scratch that",
                           "stop that", "no wait", "no stop", "forget it", "forget that"]
        if withdrawals.contains(where: { words == $0 || words.hasSuffix(" " + $0) }) { return true }
        // A terminal phrase like "bus stop" or "I can't wait" is literal.
        return body.range(of: #"(?i)(?:\A|[.!?,…]\s*)(?:stop|wait|don['’]?t)[.!?]*\s*\z"#,
                          options: .regularExpression) != nil
    }

    static func parse(_ text: String, target: PilotTarget, connected: Bool) -> Self {
        let request = classify(text, target: target, connected: connected)
        switch request {
        case .create(_, let body), .insert(let body): return withdrew(body) ? .cancel : request
        case .compose(let draft): return withdrew(draft.body) ? .cancel : request
        case .recipient(let pending): return withdrew(pending.body) ? .cancel : request
        default: return request
        }
    }

    private static func classify(_ raw: String, target: PilotTarget, connected: Bool) -> Self {
        guard target != .sample else { return .other }
        guard accepts(raw) else { return .clarify("Use one short request.") }
        let text = raw.lowercased().hasPrefix("please ") ? String(raw.dropFirst(7)) : raw
        var words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if words.hasSuffix(".") || words.hasSuffix("!") { words.removeLast() }
        if ["stop", "stop that", "cancel", "cancel it", "cancel that", "scratch that", "never mind", "nevermind", "pause", "wait"].contains(words) { return .cancel }
        if words.hasPrefix("draft text ") {
            let destination: PilotTarget = target == .home ? .textEdit : target
            if let body = NewDocument.body(text, target: destination, connected: false) {
                if destination == .textEdit, connected { return .insert(body) }
                return .create(destination, body)
            }
            return .other
        }
        for kind in [PilotTarget.notes, .textEdit] {
            if let body = NewDocument.body(text, target: kind, connected: false) {
                return .create(kind, body)
            }
        }
        if let navigation = navigation(words, target: target) { return navigation }
        switch ComposeDraft.parse(text) {
        case .draft(let draft): return .compose(draft)
        case .clarify(let hint):
            if let pending = ComposeRecipientRequest.parse(text) { return .recipient(pending) }
            return .clarify(hint)
        case .unrelated: return .other
        }
    }

    private static func navigation(_ words: String, target: PilotTarget) -> Self? {
        var command = words
        var destination: PilotTarget?
        for (name, kind) in [("safari", PilotTarget.safari), ("textedit", .textEdit), ("text edit", .textEdit)] {
            if command.hasSuffix(" in " + name) {
                destination = kind
                command.removeLast(" in ".count + name.count)
                break
            }
            for prefix in ["in " + name + ", ", "in " + name + " ", name + ", "] where command.hasPrefix(prefix) {
                destination = kind
                command.removeFirst(prefix.count)
                break
            }
            if destination != nil { break }
        }
        let phrases = command.replacingOccurrences(of: " and then ", with: " then ")
            .replacingOccurrences(of: " and ", with: " then ")
            .replacingOccurrences(of: ", then ", with: " then ").components(separatedBy: " then ")
        guard (1...4).contains(phrases.count) else { return nil }
        var steps: [DesktopStep] = []
        for phrase in phrases {
            switch phrase {
            case "go to the next tab", "switch to the next tab", "go to next tab", "switch to next tab":
                steps.append(.next)
            case "go to the previous tab", "switch to the previous tab", "go to previous tab", "switch to previous tab":
                steps.append(.previous)
            case "scroll up twice": steps += [.up, .up]
            case "scroll down twice": steps += [.down, .down]
            default:
                guard let step = DesktopStep(rawValue: phrase) else { return nil }
                steps.append(step)
            }
        }
        guard steps.count <= 4 else { return nil }
        if destination == nil, target.hasWindow { destination = target }
        if destination == nil, steps.contains(where: \.tab) { destination = .safari }
        return .navigation(destination, steps)
    }

    var destination: PilotTarget? {
        switch self {
        case .create(let kind, _): kind
        case .compose, .recipient: .compose
        case .navigation(let kind, _): kind
        default: nil
        }
    }

    func assessment(_ original: String) -> String {
        switch self {
        // A strictly parsed draft can request preparation only. Its bytes
        // are never interpreted as a second command or a send instruction.
        case .create, .insert, .compose, .recipient: "draft text"
        case .navigation(_, let steps): steps.map(\.rawValue).joined(separator: " then ")
        default: original
        }
    }
}
