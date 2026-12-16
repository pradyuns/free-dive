import Foundation

/// Only accept a whole command. The selected window, sample conversation and
/// reviewed destination cannot be changed by a phrase inside the payload.
enum LocalRequest: Equatable {
    case create(PilotTarget, String)
    case compose(ComposeDraft)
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

    static func parse(_ text: String, target: PilotTarget, connected: Bool) -> Self {
        guard target != .sample else { return .other }
        guard accepts(text) else { return .clarify("Use one short request.") }
        var words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if words.hasSuffix(".") { words.removeLast() }
        if ["stop", "cancel", "never mind", "nevermind", "pause", "wait"].contains(words) { return .cancel }
        if words.hasPrefix("draft text ") {
            let destination: PilotTarget = target == .home ? .textEdit : target
            if let body = NewDocument.body(text, target: destination, connected: connected) {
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
        case .clarify(let hint): return .clarify(hint)
        case .unrelated: return .other
        }
    }

    private static func navigation(_ words: String, target: PilotTarget) -> Self? {
        var command = words
        if command.hasPrefix("please ") { command.removeFirst("please ".count) }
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
        case .compose: .compose
        case .navigation(let kind, _): kind
        default: nil
        }
    }

    func assessment(_ original: String) -> String {
        switch self {
        case .create(_, let body): "draft text " + body
        case .compose(let draft): "draft text " + draft.body
        case .navigation(_, let steps): steps.map(\.rawValue).joined(separator: " then ")
        default: original
        }
    }
}
