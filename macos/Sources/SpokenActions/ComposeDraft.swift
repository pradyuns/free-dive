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

    func replacingRecipient(_ literal: String) -> ComposeDraft? {
        Self.resolved(channel: channel, recipient: literal, body: body)
    }

    fileprivate static func validBody(_ body: String) -> Bool {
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
        guard let draft = resolved(channel: channel, recipient: recipient, body: body) else { return help }
        return .draft(draft)
    }
}

/// A name is only a prompt for a literal recipient. It never identifies a destination.
struct ComposeRecipientRequest: Equatable, Sendable {
    let id = UUID()
    let channel: ComposeChannel
    let name: String
    let body: String

    private init(channel: ComposeChannel, name: String, body: String) {
        self.channel = channel
        self.name = name
        self.body = body
    }

    // Longest first so "to" cannot become part of a name.
    private static let prefixes: [(String, ComposeChannel)] = [
        ("draft an email to ", .email), ("write an email to ", .email), ("compose an email to ", .email),
        ("draft a message to ", .message), ("write a message to ", .message), ("compose a message to ", .message),
        ("email to ", .email), ("message to ", .message),
        ("email ", .email), ("message ", .message), ("text ", .message)
    ]

    private static let reserved: Set<String> = [
        "a", "an", "the", "to", "from", "at", "dot", "plus", "and", "or", "also", "with", "both",
        "cc", "bcc", "copy", "subject", "body", "reply", "forward", "all", "everyone", "everybody",
        "group", "team", "me", "my", "us", "them", "him", "her", "you", "it", "someone", "anyone",
        "email", "mail", "text", "sms", "message", "draft", "write", "compose", "saying",
        "send", "sent", "deliver", "submit", "now", "please", "then", "only", "just",
        "no", "not", "never", "dont", "do", "without", "but", "except", "instead", "actually",
        "cancel", "stop", "wait", "pause", "nevermind", "wrong", "scratch", "delete", "discard"
    ]

    static func parse(_ text: String) -> ComposeRecipientRequest? {
        guard text.utf8.count <= 1024 else { return nil }
        // Split once at a UTF-16 offset, even when the payload starts with a combining mark.
        let source = text as NSString
        let separator = source.range(of: "(?i) saying ", options: .regularExpression)
        guard separator.location != NSNotFound,
              source.substring(with: separator).utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let header = source.substring(to: separator.location)
        guard header.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let lower = header.lowercased()
        guard let (prefix, channel) = prefixes.first(where: { lower.hasPrefix($0.0) }) else { return nil }
        let name = String(header.dropFirst(prefix.count))
        guard name.range(of: #"\A[A-Za-z]{2,32}(?: [A-Za-z]{2,32})?\z"#, options: .regularExpression) != nil,
              name.lowercased().split(separator: " ").allSatisfy({ !reserved.contains(String($0)) }) else { return nil }
        let body = source.substring(from: NSMaxRange(separator))
        guard ComposeDraft.validBody(body) else { return nil }
        return ComposeRecipientRequest(channel: channel, name: name, body: body)
    }

    func resolving(_ literal: String) -> ComposeDraft? {
        ComposeDraft.resolved(channel: channel, recipient: literal, body: body)
    }

    func replacingBody(_ body: String) -> Self? {
        guard ComposeDraft.validBody(body) else { return nil }
        return Self(channel: channel, name: name, body: body)
    }
}

extension ComposeDraft {
    fileprivate static func resolved(channel: ComposeChannel, recipient: String, body: String) -> ComposeDraft? {
        // Dictation may group a complete international number with dashes.
        // Never add a country code, join separate addresses, or guess digits.
        var literal = recipient
        if channel == .message,
           recipient.range(of: #"\A\+[1-9][0-9]{0,2}(?:-[0-9]{1,5}){2,5}\z"#,
                           options: .regularExpression) != nil {
            literal = recipient.replacingOccurrences(of: "-", with: "")
        }
        guard accepts(literal, for: channel), validBody(body) else { return nil }
        return ComposeDraft(channel: channel, recipient: literal, body: body)
    }
}
