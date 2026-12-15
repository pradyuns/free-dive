import SwiftUI

struct SetupView: View {
    @State var session: Setup
    @State var permissions = false

    private var heading: String {
        if let issue = session.issue { return issue.title }
        if session.running { return session.voice ? "Listening" : "Ready for text" }
        if session.restarted { return "Ready to restart" }
        return permissions ? "Mac permissions" : "New session"
    }

    private func row<Content: View>(_ symbol: String, _ title: String,
                                    @ViewBuilder trailing: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 8)
            trailing()
        }.frame(height: 42)
    }

    private func primary(_ title: String, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.medium).padding(.horizontal, 16).frame(height: 32)
                .foregroundStyle(Color(nsColor: .textBackgroundColor))
                .background(Color.primary.opacity(enabled ? 1 : 0.38), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled)
    }

    private var configuration: some View {
        Group {
            row("macwindow", "Window") {
                SetupMenu(label: "Window", titles: ["Choose a window"] + Scope.allCases.map(\.rawValue),
                          value: session.scope?.rawValue ?? "Choose a window") { value in
                    if let scope = Scope(rawValue: value) { session.select(scope) }
                }
            }
            row("server.rack", "Provider") {
                SetupMenu(label: "Provider", titles: Provider.allCases.map(\.rawValue),
                          value: session.provider.rawValue) { value in
                    if let provider = Provider(rawValue: value) { session.choose(provider) }
                }
            }
            row("mic", "Use voice") {
                Toggle("Use voice", isOn: Binding(get: { session.voice }, set: { session.setVoice($0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
        }
    }

    private var access: some View {
        ForEach(session.required, id: \.self) { item in
            let granted = session.available.contains(item)
            row(item == .screen ? "macwindow" : item == .access ? "accessibility" : "mic", item.rawValue) {
                if granted {
                    Label("Allowed", systemImage: "checkmark").foregroundStyle(.secondary)
                } else {
                    Text(item == .screen ? "See this window" : item == .access ?
                         "Click and type" : "Hear commands").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var active: some View {
        Group {
            row("macwindow", "Shared window") { Text(session.scope?.rawValue ?? "Unavailable") }
            row("mic", "Microphone") { Text(session.microphoneOn ? "On" : "Off") }
            row("dollarsign.circle", session.cost == nil ? "Session cost" : "Sample cost") {
                if let cost = session.cost {
                    Text((Decimal(cost) / 1_000_000).formatted(.currency(code: "USD").precision(.fractionLength(2...6))))
                } else { Text("Unavailable").foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if let issue = session.issue {
            Button("Close demo") { NSApplication.shared.terminate(nil) }.buttonStyle(.plain)
            Spacer()
            primary("Simulate recovery") { session.clear(issue) }
        } else if session.running {
            Menu("Demo events") {
                ForEach(Health.allCases, id: \.self) { issue in
                    if session.voice || issue != .microphone {
                        Button(issue.rawValue) { session.simulate(issue) }
                    }
                }
                Button("Sample cost event") { session.receive(costMicros: 12500, session: session.id) }
            }.fixedSize()
            Spacer()
            primary("Stop session") { session.stop(); permissions = false }
                .keyboardShortcut(.cancelAction).accessibilityHint("Stops sharing and microphone input")
        } else if permissions || session.restarted {
            Button("Back") { session.stop(); permissions = false }.buttonStyle(.plain)
            Spacer()
            if session.ready { primary("Start session") { session.start() } }
            else { primary("Simulate access") { session.grantRequired() } }
        } else {
            Text("Capture and mic off").foregroundStyle(.secondary)
            Spacer()
            primary("Continue", enabled: session.scope != nil) { permissions = true }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(heading).font(.system(size: 21, weight: .semibold))
                Spacer()
                Text("Free Dive demo").font(.callout).foregroundStyle(.secondary)
            }.padding(.bottom, 14)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                if let issue = session.issue {
                    Text(issue.remedy).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                } else if session.running { active }
                else if permissions || session.restarted { access }
                else { configuration }
            }.frame(maxWidth: .infinity, minHeight: 138, alignment: .leading)
            Divider()
            Text(session.issue == nil ? session.disclosure :
                "Capture and mic are off. Pending actions have been canceled.")
                .font(.callout).foregroundStyle(.secondary).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true).frame(height: 62, alignment: .leading)
            HStack { footer }
        }.padding(24).frame(width: 428, height: 322)
            .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct SetupMenu: NSViewRepresentable {
    let label: String
    let titles: [String]
    let value: String
    let select: (String) -> Void

    final class Coordinator: NSObject {
        var select: ((String) -> Void)?
        @MainActor @objc func changed(_ sender: NSPopUpButton) {
            if let value = sender.titleOfSelectedItem { select?(value) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton()
        button.addItems(withTitles: titles)
        button.setAccessibilityLabel(label)
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        button.autoenablesItems = false
        if titles.first == "Choose a window" { button.item(at: 0)?.isEnabled = false }
        return button
    }

    func updateNSView(_ view: NSPopUpButton, context: Context) {
        context.coordinator.select = select
        view.selectItem(withTitle: value)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: 194, height: nsView.intrinsicContentSize.height)
    }
}
