import Foundation

@main
enum RecipientChecks {
    static func main() {
        let email = "A.B+tag@Example.co.uk"
        let phone = "+14155550123"
        let verbs: [(ComposeChannel, [String])] = [
            (.email, ["email", "email to", "draft an email to", "write an email to", "compose an email to"]),
            (.message, ["message", "message to", "text", "draft a message to", "write a message to", "compose a message to"])
        ]
        for (channel, prefixes) in verbs {
            let literal = channel == .email ? email : phone
            for prefix in prefixes {
                for (name, body) in [("Alice", "lunch today"), ("Pat Jones", "good morning"),
                                     ("sam", "\u{301}  Cafe\u{301} 👩🏽‍💻 saying send to Bob  ")] {
                    let text = "\(prefix) \(name) saying \(body)"
                    guard case .clarify = ComposeDraft.parse(text),
                          let request = ComposeRecipientRequest.parse(text),
                          let draft = request.resolving(literal) else { fatalError(text) }
                    precondition(request.channel == channel && request.name == name)
                    precondition(request.body.utf8.elementsEqual(body.utf8))
                    precondition(request.id != ComposeRecipientRequest.parse(text)!.id)
                    precondition(draft.id != request.id && draft.id != request.resolving(literal)!.id)
                    precondition(draft.channel == channel && draft.recipient == literal)
                    precondition(draft.body.utf8.elementsEqual(body.utf8))
                    for bad in [channel == .email ? phone : email, "", name, " " + literal, literal + " ",
                                literal + "\n", literal + "," + literal, literal + " saying hi",
                                literal + "\u{200b}", "a@localhost", "+0123456789", "mailto:" + email] {
                        precondition(request.resolving(bad) == nil, bad)
                    }
                }
            }
        }
        precondition(ComposeRecipientRequest.parse("EMAIL TO McKay SAYING hi")?.name == "McKay")
        for header in [
            "email " + email, "message " + phone, "message " + email, "email " + phone,
            "email", "email to", "email  Pat", "email Pat ", "message Pat  Jones", "text to Alice",
            "message Pat\tJones", "email Pat\u{200d}", "email Pat\u{00a0}Jones", "email Pаt",
            "message Pat\u{202e}", "message Alice\nBob", "email Alice2", "email Pat.example",
            "message Pat, Bob", "email Pat and Bob", "email Pat or Bob", "email Pat & Bob",
            "email cc Pat", "email Pat Bcc", "email from Pat", "message everyone", "email Pat at",
            "email not Pat", "message no Pat", "message Pat instead", "email cancel", "text stop",
            "never email Pat", "do not message Pat", "send an email to Pat", "message SEND Pat",
            "email Pat send", "message Pat now", "email to message Pat", "draft text Pat", "sms Pat"
        ] {
            precondition(ComposeRecipientRequest.parse(header + " saying hi") == nil, header)
        }
        let prefix = "message Alice saying "
        for body in ["", "  ", "x\0y", "x\r\nBcc: y", "x\u{2028}y", "\u{202e}bad"] {
            precondition(ComposeRecipientRequest.parse(prefix + body) == nil)
        }
        precondition(ComposeRecipientRequest.parse("message Alice") == nil)
        let limit = prefix + String(repeating: "a", count: 1024 - prefix.utf8.count - 3) + "あ"
        precondition(ComposeRecipientRequest.parse(limit)?.resolving(phone) != nil)
        precondition(ComposeRecipientRequest.parse(limit + "x") == nil)
        print("Offline recipient checks passed")
    }
}
