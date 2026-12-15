import SwiftUI

struct SetupView: View {
    @State var session: Setup
    @State var permissions = false
    private let violet = Color(red: 0.31, green: 0.22, blue: 0.78)
    private let ink = Color(red: 0.11, green: 0.1, blue: 0.21)

    private var heading: String {
        if let issue = session.issue { return issue.title }
        if session.running { return session.voice ? "Listening" : "Ready for text" }
        if session.restarted { return "Ready to restart" }
        if permissions { return "Mac access" }
        return "Set up Free Dive"
    }

    private var bloom: some View {
        ZStack {
            ForEach(0..<8, id: \.self) { i in
                Ellipse()
                    .fill(LinearGradient(colors: [i.isMultiple(of: 2) ? .pink : .cyan, violet],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 32, height: 58).rotationEffect(.degrees(14))
                    .offset(y: -26).rotationEffect(.degrees(Double(i) * 45)).opacity(0.8)
            }
            Circle().fill(.white).frame(width: 23, height: 23)
        }.frame(width: 118, height: 118).saturation(session.issue == nil ? 1 : 0.24)
            .shadow(color: violet.opacity(0.18), radius: 14, y: 8).accessibilityHidden(true)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Free Dive").font(.title3.bold())
            Spacer()
            bloom.frame(maxWidth: .infinity)
            Spacer()
            Label(session.running ? (session.scope?.rawValue ?? "Window") + " shared" : "Capture off",
                  systemImage: session.running ? "macwindow" : "eye.slash")
            Label(session.microphoneOn ? "Mic on" : "Mic off",
                  systemImage: session.microphoneOn ? "mic.fill" : "mic.slash")
        }.font(.body.weight(.medium)).padding(26).frame(width: 208)
        .background(LinearGradient(colors: [Color(red: 0.8, green: 0.94, blue: 1),
                                            Color(red: 0.9, green: 0.87, blue: 1),
                                            Color(red: 1, green: 0.9, blue: 0.82)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private func primary(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 11)
                .foregroundStyle(.white).background(violet, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Choose a window").font(.headline)
            HStack(spacing: 12) {
                ForEach(Scope.allCases, id: \.self) { window in
                    let selected = session.scope == window
                    Button {
                        session.select(window)
                    } label: {
                        Label(window.rawValue, systemImage: window.symbol)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(selected ? violet.opacity(0.09) : Color.white)
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(selected ? violet : ink.opacity(0.18), lineWidth: selected ? 2 : 1))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack {
                Text("Provider")
                Spacer()
                Picker("Provider", selection: Binding(get: { session.provider }, set: { session.choose($0) })) {
                    ForEach(Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
            }
            Toggle("Use voice", isOn: Binding(get: { session.voice }, set: { session.setVoice($0) }))
                .toggleStyle(.switch).tint(violet)
            Divider()
            Text(session.disclosure).foregroundStyle(ink.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            primary("Continue") { permissions = true }
                .disabled(session.scope == nil).opacity(session.scope == nil ? 0.45 : 1)
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(session.disclosure).fixedSize(horizontal: false, vertical: true)
            ForEach(session.required, id: \.self) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.rawValue).font(.headline)
                        Text(item == .screen ? "See the chosen window" : item == .access ?
                             "Click and type for you" : "Hear your commands").foregroundStyle(ink.opacity(0.75))
                    }
                    Spacer()
                    Image(systemName: session.available.contains(item) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(violet).accessibilityLabel(session.available.contains(item) ? "Allowed" : "Required")
                }
            }
            Spacer(minLength: 0)
            if session.ready {
                primary("Start new session") { session.start() }
            } else {
                primary("Simulate granting access") { session.grantRequired() }
            }
            Button("Back to settings") { session.stop(); permissions = false }.buttonStyle(.plain).foregroundStyle(violet)
        }
    }

    private var active: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(session.disclosure).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text(session.cost == nil ? "Session cost" : "Sample session cost")
                Spacer()
                if let cost = session.cost {
                    Text((Decimal(cost) / 1_000_000).formatted(.currency(code: "USD").precision(.fractionLength(2...6))))
                } else { Text("Unavailable").foregroundStyle(ink.opacity(0.75)) }
            }
            Text("Stop ends sharing and cancels pending actions.").foregroundStyle(ink.opacity(0.75))
            Spacer()
            Menu("Simulate interruption") {
                ForEach(Health.allCases, id: \.self) { issue in
                    if session.voice || issue != .microphone {
                        Button(issue.rawValue) { session.simulate(issue) }
                    }
                }
                Button("Sample cost event") { session.receive(costMicros: 12500, session: session.id) }
            }
            primary("Stop session") { session.stop(); permissions = false }
                .keyboardShortcut(.cancelAction).accessibilityHint("Stops sharing and microphone input")
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            status
            VStack(alignment: .leading, spacing: 17) {
                Text("DEMO  /  NO LIVE ACCESS").font(.caption.bold()).tracking(1.2).foregroundStyle(violet)
                Text(heading).font(.system(size: 27, weight: .semibold))
                if let issue = session.issue {
                    Text("Sharing has stopped. Pending actions are canceled.").fontWeight(.medium)
                    Text(issue.remedy).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    primary("Simulate recovery") { session.clear(issue) }
                    Button("Close demo") { NSApplication.shared.terminate(nil) }.buttonStyle(.plain)
                } else if session.running {
                    active
                } else if permissions || session.restarted {
                    access
                } else {
                    configuration
                }
            }.padding(30).frame(width: 382)
        }.frame(width: 590, height: 452).background(Color.white).foregroundStyle(ink)
            .environment(\.colorScheme, .light)
    }
}
