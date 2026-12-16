import AppKit

@MainActor
private final class FakeComposer: ComposeService {
    var recipients: [String]?
    var available = true
    var forgetRecipient = false
    var requests: [[Any]] = []
    var onPerform: (() -> Void)?

    func canPerform(withItems items: [Any]?) -> Bool {
        precondition(items?.count == 1 && items?.first is String)
        if forgetRecipient { recipients = nil }
        return available
    }

    func perform(withItems items: [Any]) {
        requests.append(items)
        onPerform?()
    }
}

@main
enum Checks {
    static func parse(_ text: String) -> ComposeDraft {
        guard case .draft(let draft) = ComposeDraft.parse(text) else { fatalError("Expected draft for \(text)") }
        return draft
    }

    @MainActor
    static func main() {
        let email = parse("Draft an email to alex@example.com saying Hi there")
        let message = parse("Message +14155550123 saying Meet at five")
        precondition(email.channel == .email && email.recipient == "alex@example.com" && email.body == "Hi there")
        precondition(message.channel == .message && message.recipient == "+14155550123" && message.body == "Meet at five")
        precondition(parse("Text +442079460123 saying hey").channel == .message)
        let spoken = parse("Message +1-202-555-0124 saying café")
        precondition(spoken.channel == .message && spoken.recipient == "+12025550124" && spoken.body == "café")
        for invalid in ["+1-202--555-0124", "+1-202-555-0124-", "+1-202-555-0124-+1-202-555-0123",
                        "+12025550124-12025550123", "+1-202-555-0124 ext 5", "+1-202-555-0124,5",
                        "+1-202A555-0124", "+1-202-555-0124;body=oops"] {
            guard case .clarify = ComposeDraft.parse("Text " + invalid + " saying hello") else {
                fatalError("Invalid phone formatting reached a draft")
            }
        }
        precondition(parse("EMAIL A.B+tag@Example.co.uk SAYING ok").recipient == "A.B+tag@Example.co.uk")
        for text in ["Open Notes", "Draft text tomorrow", "Select all text", "Create a new document saying hi"] {
            precondition(ComposeDraft.parse(text) == .unrelated)
        }
        for text in [
            "Email Alice saying hi", "Message Sam saying hey", "Message Sam Smith saying hello",
            "Don't email a@example.com saying hello", "Do not message +14155550123 saying cancel",
            "Never draft an email to a@example.com saying ok", "No, message +14155550123 saying hi",
            "Email not a@example.com saying hi", "Send an email to a@example.com saying hi",
            "Email from a@example.com to b@example.com saying hi", "Email a@example.com cc b@example.com saying hi",
            "Message +14155550123 or +14155550124 saying hey", "Email saying hello to a@example.com",
            "Message a@example.com saying hi", "Email +14155550123 saying hi", "Message +14155550123",
            "Email alex@example.com saying ", "Email a@example.com saying    ", "Email a@example.com saying x\0y",
            "Email a@example.com saying hi\r\nBcc: x@example.com", "Message +14155550123 saying \u{202e}bad",
            "Email a@example.com saying " + String(repeating: "あ", count: 350)
        ] {
            guard case .clarify = ComposeDraft.parse(text) else { fatalError("Expected clarification for \(text)") }
        }
        for value in ["a@@example.com", ".a@example.com", "a..b@example.com", "a@-example.com", "a@example..com",
                      "a@example.com,b@example.com", "a@example.com?bcc=x@example.com", "a%0D%0A@example.com",
                      "a@example.com\n", "a@example.com\r\nTo:b@example.com", "a\u{200b}@example.com",
                      "a@examplе.com", "mailto:a@example.com", "a@localhost", String(repeating: "a", count: 65) + "@example.com"] {
            guard case .clarify = ComposeDraft.parse("Email \(value) saying hi") else { fatalError(value) }
        }
        for value in ["14155550123", "+0123456789", "+123", "+1234567890123456", "+1 415 555 0123",
                      "+14155550123&body=x", "sms:+14155550123", "+١٤١٥٥٥٥٠١٢٣", "+14155550123,+14155550124"] {
            guard case .clarify = ComposeDraft.parse("Message \(value) saying hi") else { fatalError(value) }
        }

        let fake = FakeComposer()
        var names: [NSSharingService.Name] = []
        let handoff = ComposeHandoff { names.append($0); return fake }
        handoff.prepare(email)
        handoff.cancel()
        precondition(handoff.open(email.id) == .stale)
        handoff.prepare(email)
        precondition(handoff.open(email.id) == .stale)
        let superseded = email.replacingBody("before")!
        handoff.prepare(superseded)
        handoff.prepare(message)
        precondition(handoff.open(superseded.id) == .stale)
        precondition(names.isEmpty && fake.requests.isEmpty)
        fake.onPerform = { precondition(handoff.open(message.id) == .stale) }
        precondition(handoff.open(message.id) == .requested)
        fake.onPerform = nil
        handoff.prepare(message)
        precondition(handoff.open(message.id) == .stale)
        precondition(names == [.composeMessage] && fake.requests.count == 1)
        precondition(fake.recipients == [message.recipient] && fake.requests[0] as? [String] == [message.body])

        for body in ["  Cafe\u{301} 👩🏽‍💻  ", "\u{301}start", "你好 مرحبا saying hi!",
                     "sms:+14155550124?body=one&to=two#fragment", "mailto:a@example.com?bcc=x%0D%0A",
                     "“send” & <html> \"; $(echo example) saying hello"] {
            for (prefix, service) in [("Email a@example.com", NSSharingService.Name.composeEmail),
                                      ("Message +14155550123", .composeMessage)] {
                let draft = parse(prefix + " saying " + body)
                precondition(draft.body.utf8.elementsEqual(body.utf8))
                handoff.prepare(draft)
                precondition(handoff.open(draft.id) == .requested)
                precondition(names.last == service && fake.recipients == [draft.recipient])
                guard let items = fake.requests.last as? [String], items.count == 1,
                      items[0].utf8.elementsEqual(body.utf8) else { fatalError("Changed payload") }
            }
        }
        precondition(email.replacingBody(" ") == nil && email.replacingBody("a\nb") == nil)
        let edited = email.replacingBody("changed")!
        precondition(edited.id != email.id && edited.recipient == email.recipient && edited.body == "changed")
        let count = fake.requests.count
        fake.available = false
        handoff.prepare(edited)
        precondition(handoff.open(email.id) == .stale)
        precondition(handoff.open(edited.id) == .unavailable && handoff.open(edited.id) == .stale)
        fake.available = true
        fake.forgetRecipient = true
        let another = message.replacingBody("another")!
        handoff.prepare(another)
        precondition(handoff.open(another.id) == .unavailable && fake.requests.count == count)
        let missing = ComposeHandoff { _ in nil }
        missing.prepare(email)
        precondition(missing.open(email.id) == .unavailable && missing.open(email.id) == .stale)
        print("Offline compose checks passed")
    }
}
