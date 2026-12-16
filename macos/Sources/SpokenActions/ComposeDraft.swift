import Foundation

enum ComposeChannel: Sendable { case email, message }

enum ComposeParse: Equatable, Sendable {
    case unrelated
    case clarify(String)
    case draft(ComposeDraft)
}

struct ComposeDraft: Equatable, Sendable {
    let id = UUID()
    let channel: ComposeChannel
    let recipient: String
    let body: String

    private init(channel: ComposeChannel, recipient: String, body: String) {
        self.channel = channel
        self.recipient = recipient
        self.body = body
    }

    func replacingBody(_ body: String) -> ComposeDraft? {
        guard Self.validBody(body) else { return nil }
        return ComposeDraft(channel: channel, recipient: recipient, body: body)
    }

    private static func validBody(_ body: String) -> Bool {
        guard body.utf8.count <= 1024, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return body.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0x200C, 0x200D: return true // Joining scripts and emoji
            case 0x2028, 0x2029: return false
            default: return !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
            }
        }
    }

    // A conservative ASCII subset. No display names, escaping, lists or URI syntax.
    private static func accepts(_ recipient: String, for channel: ComposeChannel) -> Bool {
        switch channel {
        case .message:
            return recipient.range(of: #"\A\+[1-9][0-9]{7,14}\z"#, options: .regularExpression) != nil
        case .email:
            let parts = recipient.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, recipient.utf8.count <= 254, parts[0].utf8.count <= 64 else { return false }
            let local = #"[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*"#
            let domain = #"(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}"#
            return recipient.range(of: #"\A"# + local + "@" + domain + #"\z"#, options: .regularExpression) != nil
        }
    }

    static func parse(_ text: String) -> ComposeParse {
        let help = ComposeParse.clarify("Use one explicit email address or international number starting with +, followed by “saying” and your text.")
        guard text.utf8.count <= 1024 else { return help }
        guard !text.lowercased().hasPrefix("draft text ") else { return .unrelated }
        guard text.range(of: #"(?i)\b(?:e-?mail|message|sms|text(?= .* saying ))\b|@|\+[0-9]"#, options: .regularExpression) != nil
        else { return .unrelated }

        // Split once. Work in UTF-16 offsets to preserve even a combining mark
        // immediately after the single delimiter space, without normalizing it.
        let source = text as NSString
        let separator = source.range(of: "(?i) saying ", options: .regularExpression)
        guard separator.location != NSNotFound else { return help }
        let header = source.substring(to: separator.location)
        guard header.utf8.allSatisfy({ (32...126).contains($0) }),
              let space = header.lastIndex(of: " ") else { return help }
        let verb = header[..<space].lowercased()
        let channel: ComposeChannel
        switch verb {
        case "email", "email to", "draft an email to", "write an email to", "compose an email to":
            channel = .email
        case "message", "message to", "text", "draft a message to", "write a message to", "compose a message to":
            channel = .message
        default: return help
        }
        let recipient = String(header[header.index(after: space)...])
        let body = source.substring(from: NSMaxRange(separator))
        guard accepts(recipient, for: channel), validBody(body) else { return help }
        return .draft(ComposeDraft(channel: channel, recipient: recipient, body: body))
    }
}
