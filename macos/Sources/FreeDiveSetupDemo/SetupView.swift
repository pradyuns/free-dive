import SwiftUI

private struct Petals: View {
    var size: CGFloat
    var body: some View {
        ZStack {
            ForEach(0..<8, id: \.self) { n in
                Ellipse().fill(Color.primary.opacity(0.86))
                    .frame(width: size * 0.22, height: size * 0.42)
                    .rotationEffect(.degrees(20)).offset(y: -size * 0.29)
                    .rotationEffect(.degrees(Double(n) * 45))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct ActionButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(nsColor: .textBackgroundColor))
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(Color.primary, in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// The entire returning-user surface lives in the menu bar popover.
struct Launcher: View {
    let session: Setup
    var body: some View {
        VStack(spacing: 15) {
            HStack(spacing: 8) {
                Petals(size: 20)
                Text("Free Dive").font(.system(size: 15, weight: .semibold))
                Spacer()
                Menu {
                    Button("Settings…") { session.openSettings() }
                    Button("Quit Free Dive") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Free Dive options")
            }
            ActionButton(title: "Start session") { session.start() }.disabled(!session.ready)
        }.padding(16).frame(width: 258).background(Color(nsColor: .textBackgroundColor))
    }
}

struct LiveStrip: View {
    let session: Setup
    var body: some View {
        HStack(spacing: 10) {
            Petals(size: 20)
            Text(session.scope?.rawValue ?? "Paused").fontWeight(.medium)
            Image(systemName: session.microphoneOn ? "mic.fill" : "mic.slash")
                .accessibilityLabel(session.microphoneOn ? "Microphone on" : "Microphone off")
            Text("Demo").foregroundStyle(.secondary)
            if let cost = session.cost {
                Text((Decimal(cost) / 1_000_000).formatted(.currency(code: "USD").precision(.fractionLength(2...6))))
            }
            Divider().frame(height: 14)
            Button { session.stop() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill").font(.caption)
                    Text("Stop").fontWeight(.semibold)
                }.frame(height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Stop session")
        }.padding(.horizontal, 16).frame(height: 44)
            .background(.black.opacity(0.93), in: Capsule()).environment(\.colorScheme, .dark)
            .fixedSize()
    }
}

enum SetupPage: Int { case welcome, preferences, permissions }

struct SetupView: View {
    let session: Setup
    @State private var page: SetupPage
    init(session: Setup, page: SetupPage? = nil) {
        self.session = session
        _page = State(initialValue: page ?? (session.configured ? .preferences : .welcome))
    }

    private func title(_ value: String) -> some View {
        Text(value).font(.system(size: 31, weight: .medium, design: .serif))
            .tracking(-0.7).accessibilityAddTraits(.isHeader)
    }
    private func copy(_ value: String) -> some View {
        Text(value).font(.system(size: 14)).lineSpacing(4)
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .welcome:
            Spacer()
            Petals(size: 54)
            title("Welcome to Free Dive")
            copy("Say or type what you want to do. Free Dive works in the active app and asks before it sends, pays or deletes.")
            Spacer()
            if session.shortcutAvailable {
                HStack(spacing: 5) {
                    Text("Hold").foregroundStyle(.secondary)
                    ForEach(["⌃", "⌥", "Space"], id: \.self) { key in
                        Text(key).fontWeight(.medium).padding(.horizontal, 7).frame(height: 24)
                            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
                    }
                    Text("for a quick command.").foregroundStyle(.secondary)
                }.accessibilityElement(children: .ignore).accessibilityLabel("Hold Control Option Space for a quick command")
            }
        case .preferences:
            title(session.configured ? "Settings" : "Choose your provider")
            copy("Type commands or turn on voice. You can change these choices later in Settings.")
            Spacer()
            HStack {
                Text("Provider")
                Spacer()
                SetupMenu(label: "Provider", titles: Provider.allCases.map(\.rawValue),
                          value: session.provider.rawValue) { value in
                    if let provider = Provider(rawValue: value) { session.choose(provider) }
                }
            }
            Divider()
            HStack {
                Text("Use voice")
                Spacer()
                Toggle("Use voice", isOn: Binding(get: { session.voice }, set: { session.setVoice($0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Spacer()
            copy(session.disclosure)
        case .permissions:
            title("Allow Mac access")
            copy("This demo simulates access. The app needs these permissions to work in the active window.")
            Spacer()
            ForEach(session.required, id: \.self) { item in
                HStack(spacing: 14) {
                    Image(systemName: item == .screen ? "macwindow" : item == .access ? "cursorarrow" : "mic")
                        .font(.title3).frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.rawValue).fontWeight(.medium)
                        Text(item == .screen ? "See the active window" : item == .access ?
                             "Click and type for you" : "Hear your commands").foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !session.configured {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { i in
                        Capsule().fill(Color.primary.opacity(i <= page.rawValue ? 0.85 : 0.1)).frame(height: 3)
                    }
                }.accessibilityLabel("Step \(page.rawValue + 1) of 3")
            }
            content
            Spacer(minLength: 4)
            HStack {
                if page != .welcome {
                    Button(page == .preferences && session.configured ? "Cancel" : "Back") {
                        if page == .permissions { page = .preferences }
                        else if session.configured { session.cancelSettings() }
                        else { page = .welcome }
                    }.buttonStyle(.plain)
                }
                Spacer()
                ActionButton(title: page == .permissions ? "Finish setup" :
                             page == .preferences && session.missing.isEmpty ? "Save" : "Continue") {
                    switch page {
                    case .welcome: page = .preferences
                    case .preferences:
                        if session.missing.isEmpty { session.save() } else { page = .permissions }
                    case .permissions:
                        session.grantRequired()
                        session.save()
                    }
                }.frame(width: 142).keyboardShortcut(.defaultAction)
            }
        }.padding(32).frame(width: 472, height: 454)
            .background(Color(nsColor: .textBackgroundColor))
    }
}

struct RecoveryView: View {
    let session: Setup
    var body: some View {
        if let issue = session.issue {
            VStack(alignment: .leading, spacing: 18) {
                Text(issue.title).font(.title2.bold())
                Text(issue.remedy).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Text("Capture and microphone are off.").foregroundStyle(.secondary)
                ActionButton(title: "Simulate recovery") { session.clear(issue) }
            }.padding(24).frame(width: 344).background(Color(nsColor: .textBackgroundColor))
        }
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
