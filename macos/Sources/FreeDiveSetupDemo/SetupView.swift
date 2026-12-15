import SwiftUI

struct SetupView: View {
    let session: Setup
    @State var permissions = false

    private var heading: String {
        if let issue = session.issue { return issue.title }
        if session.running { return session.voice ? "Listening" : "Ready for text" }
        if !session.settings { return "Free Dive" }
        if permissions { return "Mac permissions" }
        return session.configured ? "Settings" : "Set up Free Dive"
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

    private var idle: some View {
        Group {
            row("macwindow", "Active app") { Text(session.scope?.rawValue ?? "Unavailable") }
            row("keyboard", "Hold for quick use") {
                Text(session.shortcutAvailable ? "⌃ ⌥ Space" : "Shortcut unavailable")
                    .fontWeight(.medium).accessibilityLabel(session.shortcutAvailable ?
                        "Control Option Space" : "Shortcut unavailable")
            }
            row("mic.slash", "Microphone") { Text("Off") }
        }
    }

    private var note: String {
        if session.issue != nil { return "Capture and mic are off. Pending actions have been canceled." }
        if session.settings { return session.disclosure }
        if session.mode == .quick { return "Release the shortcut to stop." }
        if session.running { return "Free Dive stays on across commands. Click Stop or press Esc here to end." }
        if session.scope == nil { return "Switch to an eligible app to start." }
        return "Start keeps Free Dive on until you click Stop. Capture is off right now."
    }

    @ViewBuilder private var footer: some View {
        if let issue = session.issue {
            Button("Close demo") { NSApplication.shared.terminate(nil) }.buttonStyle(.plain)
            Spacer()
            primary("Simulate recovery") { session.clear(issue) }
        } else if session.running {
            Menu("Demo events") {
                Button("Switch app") { session.focus(session.scope == .mail ? .notes : .mail) }
                ForEach(Health.allCases, id: \.self) { issue in
                    if session.voice || issue != .microphone {
                        Button(issue.rawValue) { session.simulate(issue) }
                    }
                }
                Button("Sample cost event") { session.receive(costMicros: 12500, session: session.id) }
            }.fixedSize()
            Spacer()
            primary("Stop") { session.stop() }
                .keyboardShortcut(.cancelAction).accessibilityHint("Stops sharing and microphone input")
        } else if !session.settings {
            Button { session.openSettings() } label: {
                Label("Settings", systemImage: "gearshape")
            }.buttonStyle(.plain)
            Spacer()
            primary("Start", enabled: session.ready) { session.start() }
        } else if permissions {
            Button("Back") { permissions = false }.buttonStyle(.plain)
            Spacer()
            primary("Simulate access") {
                session.grantRequired()
                session.save()
                permissions = false
            }
        } else {
            Text("Capture and mic off").foregroundStyle(.secondary)
            Spacer()
            primary(session.missing.isEmpty ? "Save" : "Continue") {
                if session.missing.isEmpty { session.save() } else { permissions = true }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(heading).font(.system(size: 21, weight: .semibold))
                Spacer()
                Text("Demo · No live access").font(.callout).foregroundStyle(.secondary)
            }.padding(.bottom, 14)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                if let issue = session.issue {
                    Text(issue.remedy).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                } else if session.running { active }
                else if !session.settings { idle }
                else if permissions { access }
                else { configuration }
            }.frame(maxWidth: .infinity, minHeight: 138, alignment: .leading)
            Divider()
            Text(note)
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
