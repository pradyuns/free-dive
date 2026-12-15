import SwiftUI

enum DemoContact: CaseIterable {
    case freeDive, studio
    var name: String { self == .freeDive ? "Chandhan K." : "Chandhan R." }
    var organization: String { self == .freeDive ? "Free Dive" : "Studio North" }
    var email: String { self == .freeDive ? "chandhan@freedive.example" : "chandhan@studio.example" }
    var handle: String { self == .freeDive ? "@chandhank" : "@chandhanr" }
}

enum DemoScenario: String, CaseIterable {
    case email = "Email", longDraft = "Long draft", message = "Message", draftOnly = "Draft only"
    case payment = "Payment", deletion = "Deletion"
    var needsRecipient: Bool { self != .payment && self != .deletion }
}

enum ReviewEffect: Equatable {
    case email(DemoContact), message(DemoContact), payment, deletion

    var action: String {
        switch self {
        case .email, .message: "Send"
        case .payment: "Pay"
        case .deletion: "Delete"
        }
    }

    var description: String {
        switch self {
        case .email(let contact): "Send to " + contact.email
        case .message(let contact): "Send to " + contact.handle + " in " + contact.organization
        case .payment: "Pay Trail Goods $54.20"
        case .deletion: "Permanently delete Field notes.pdf"
        }
    }
}

/// Only fixture replies are parsed here. No voice input can resolve a commitment.
struct DemoDraft {
    let scenario: DemoScenario
    private(set) var recipient: DemoContact?
    private(set) var ambiguous = false

    init(scenario: DemoScenario = .email) { self.scenario = scenario }

    mutating func changeRecipient() {
        recipient = nil
        ambiguous = false
    }

    mutating func reply(_ text: String) {
        guard scenario.needsRecipient, recipient == nil else { return }
        switch text.lowercased() {
        case "the first one", "free dive": recipient = .freeDive
        case "the second one", "studio north": recipient = .studio
        default: ambiguous = true
        }
    }

    var commit: ReviewEffect? {
        switch scenario {
        case .email, .longDraft: recipient.map(ReviewEffect.email)
        case .message: recipient.map(ReviewEffect.message)
        case .draftOnly: nil
        case .payment: .payment
        case .deletion: .deletion
        }
    }
}

struct DraftView: View {
    let draft: DemoDraft
    let status: SessionStatus
    let reply: (String) -> Void
    let change: () -> Void
    let cancel: () -> Void

    private var message: Bool { draft.scenario == .message }

    private func underlined(_ value: String) -> some View {
        Text(value).fontWeight(.semibold).overlay(alignment: .bottom) {
            GeometryReader { geo in
                Path { path in
                    path.move(to: CGPoint(x: -1, y: 4))
                    path.addQuadCurve(to: CGPoint(x: geo.size.width + 2, y: 2),
                                      control: CGPoint(x: geo.size.width / 2, y: -1))
                }.stroke(.orange, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }.frame(height: 6).offset(y: 6)
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            underlined(draft.ambiguous ? "Free Dive or Studio North?" : "Which Chandhan?")
                .font(.headline)
            ForEach(DemoContact.allCases, id: \.self) { contact in
                Button { reply(contact.organization) } label: {
                    HStack(spacing: 12) {
                        Text(contact == .freeDive ? "1" : "2")
                            .font(.callout.bold()).foregroundStyle(.brown)
                            .frame(width: 23, height: 23).background(.yellow.opacity(0.32), in: Circle())
                        Text(contact == .freeDive ? "CK" : "CR").font(.caption.bold()).foregroundStyle(.white)
                            .frame(width: 34, height: 34).background(contact == .freeDive ? Color.teal : .indigo, in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(contact.name + " · " + contact.organization).fontWeight(.semibold)
                            Text(message ? contact.handle : contact.email).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider()
            }
            Button("Neither of these", action: cancel).buttonStyle(.plain).foregroundStyle(Color.accentColor)
            HStack {
                Text("Simulate a reply").foregroundStyle(.secondary)
                ForEach(["The first one", "Studio North", "Chandhan"], id: \.self) { text in
                    Button(text) { reply(text) }
                }
            }.controlSize(.small)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if status == .privacy || status == .stopped {
                Text(status.rawValue)
            } else if status == .clarify {
                choices
            } else if let recipient = draft.recipient {
                HStack(spacing: 10) {
                    Text("To").foregroundStyle(.secondary)
                    underlined(recipient.name)
                    Text(message ? recipient.organization + " · " + recipient.handle : recipient.email)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if status != .complete { Button("Change", action: change).buttonStyle(.plain).foregroundStyle(Color.accentColor) }
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !message { Text("Saturday’s hike").fontWeight(.semibold) }
                        Text("Hey Chandhan,")
                        Text("Let’s meet at the trailhead at 8 tomorrow. I’ll bring coffee.")
                        if draft.scenario == .longDraft {
                            Text("We’ll follow the creek until we reach the footbridge. The first mile is shaded, so I’m bringing a light jacket.")
                            Text("If the tide is high we can take the ridge instead and stop at the overlook for lunch.")
                            Text("Could you download the offline map? Reception was patchy near the second turn.")
                            Text("I’ll bring the camera and a spare water bottle. See you there!")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).lineSpacing(3)
                }
            } else if draft.scenario == .payment {
                underlined("Trail Goods")
                Text("Daypack × 1   ·   $50.00 + $4.20 tax")
                Text("Visa ending 4242")
                Divider()
                underlined("Total $54.20").font(.headline)
            } else if draft.scenario == .deletion {
                underlined("Field notes.pdf")
                Text("Documents · Permanent deletion can’t be undone.")
            } else {
                Text("No recipient selected. Nothing sent.")
            }
            Spacer(minLength: 0)
        }.padding(20).frame(width: 580, height: 260, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
    }
}
