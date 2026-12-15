import SwiftUI

private let muted = Color(white: 0.69)
private let divider = Color.white.opacity(0.10)
private let field = Color(white: 0.15)

private struct Primary: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold).padding(.vertical, 9).padding(.horizontal, 16)
            .foregroundStyle(Color(white: 0.1)).background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct SetupView: View {
    let session: Setup
    let preview: Bool
    @State private var input = ""
    @State private var editing = false
    @State private var confirmingRemoval = false
    @State private var login: Task<Void, Never>?

    private func go(_ page: Page) {
        input = ""
        editing = false
        session.navigate(page)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                SetupBloom(active: false, size: 31)
                Text("Free Dive").font(.system(size: 16, weight: .semibold))
            }.padding(.leading, 6).padding(.bottom, 23)
            ForEach(Page.allCases, id: \.self) { page in
                Button { go(page) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: page.icon).frame(width: 16)
                        Text(page.rawValue).font(.system(size: 12.5)).lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 9).frame(height: 36)
                        .background(session.page == page ? Color.white.opacity(0.10) : .clear,
                                    in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(session.page == page ? Color.white : Color(white: 0.76))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(session.connecting || session.issue != nil || (session.running && page != .home) || (page == .home && !session.configured))
                    .accessibilityAddTraits(session.page == page ? .isSelected : [])
                if page == .home { Divider().padding(.vertical, 5).padding(.horizontal, 8) }
            }
            Spacer()
            Text(preview ? "Interactive preview" : "Demo · Capture off")
                .font(.caption).foregroundStyle(muted).padding(.leading, 9)
        }.padding(.horizontal, 11).padding(.top, 55).padding(.bottom, 20)
            .frame(width: 183).background(Color(red: 0.133, green: 0.137, blue: 0.149))
    }

    private var home: some View {
        VStack(spacing: 0) {
            Spacer()
            SetupBloom(active: session.running, size: 88).padding(.bottom, 34)
            Button {
                if session.running { session.stop() } else { session.start() }
            } label: {
                Label(session.running ? "Stop session" : "Start session",
                      systemImage: session.running ? "stop.fill" : "play.fill")
                    .font(.system(size: 15)).frame(width: 154, height: 24)
            }.buttonStyle(Primary()).disabled(!session.ready && !session.running)
            Group {
                if session.running {
                    Text(session.mode == .quick ? "Release to stop" : "Session active · " + (session.scope?.rawValue ?? ""))
                } else if session.shortcutAvailable {
                    HStack(spacing: 5) {
                        Text("Hold")
                        ForEach(["⌃", "⌥", "Space"], id: \.self) { key in
                            Text(key).padding(.horizontal, 5).padding(.vertical, 2)
                                .background(field, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(divider))
                        }
                        Text("for quick use")
                    }.accessibilityElement(children: .ignore)
                        .accessibilityLabel("Hold Control Option Space for quick use")
                } else { Text("Shortcut unavailable") }
            }.font(.callout).foregroundStyle(muted).frame(height: 24).padding(.top, 16)
            Spacer()
            Divider()
            HStack {
                Button { go(.provider) } label: {
                    HStack(spacing: 7) {
                        Circle().fill(.mint).frame(width: 6, height: 6)
                        Text(session.provider.rawValue)
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }
                Spacer()
                if let cost = session.cost {
                    Text((Decimal(cost) / 1_000_000).formatted(.currency(code: "USD").precision(.fractionLength(2...6))))
                }
                Button { go(.voice) } label: {
                    Label(session.voice ? "Voice enabled" : "Text only", systemImage: session.voice ? "mic" : "mic.slash")
                }
            }.buttonStyle(.plain).foregroundStyle(Color(white: 0.81)).padding(.top, 18)
        }.padding(.horizontal, 28).padding(.bottom, 20).padding(.top, 24)
    }

    private var provider: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose how Free Dive connects to a model.").foregroundStyle(muted)
            Text("Provider").fontWeight(.medium).padding(.top, 16)
            Menu {
                ForEach(Provider.allCases, id: \.self) { choice in
                    Button(choice.rawValue) {
                        input = ""
                        editing = false
                        session.choose(choice)
                    }
                }
            } label: { Text(session.provider.rawValue) }
                .menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 38)
                .frame(maxWidth: .infinity).background(field, in: RoundedRectangle(cornerRadius: 8))
                .disabled(session.connecting)
            if session.provider == .chatGPT {
                if session.hasKey {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Using ChatGPT plan").fontWeight(.medium)
                            Link("Manage usage", destination: URL(string: "https://chatgpt.com/#settings/Usage")!)
                        }
                        Spacer()
                        Button("Disconnect") { confirmingRemoval = true }
                    }.padding(.top, 18)
                } else if session.connecting {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Complete sign-in in your browser")
                        Spacer()
                        Button("Cancel") { login?.cancel() }
                    }.padding(.top, 18)
                } else {
                    Button { login = Task { await session.signIn() } } label: {
                        Text("Sign in with ChatGPT").frame(maxWidth: .infinity)
                    }.buttonStyle(Primary()).padding(.top, 18)
                }
                if session.canDisconnectSavedAccount {
                    Button("Disconnect saved account") { confirmingRemoval = true }
                }
                Text("Use an eligible ChatGPT plan without an API key.").foregroundStyle(muted)
                if let message = session.signInMessage { Text(message).foregroundStyle(.orange) }
            } else {
                HStack {
                    Text("API key").fontWeight(.medium)
                    Spacer()
                    if let url = session.provider.keyURL { Link("Get API key ↗", destination: url) }
                }.padding(.top, 16)
                HStack {
                    if session.hasKey && !editing {
                        Text("••••••••••••••••").tracking(2)
                        Spacer()
                        Button("Replace") { editing = true }
                        Button("Remove") { confirmingRemoval = true }
                    } else {
                        SecureField(preview ? "Sample key only" : "Paste your API key", text: $input).textFieldStyle(.plain)
                            .privacySensitive().accessibilityLabel("API key for " + session.provider.rawValue)
                        Button("Save key") {
                            if session.storeKey(input) { input = ""; editing = false }
                        }.disabled(input.isEmpty)
                    }
                }.padding(.horizontal, 12).frame(height: 38)
                    .background(field, in: RoundedRectangle(cornerRadius: 8))
                Label(preview ? "Sample only · No key saved" : "Stored in your Mac’s Keychain", systemImage: "lock").font(.callout).foregroundStyle(muted)
            }
            if session.keyError { Text("Check your key and Keychain access.").foregroundStyle(.orange) }
        }.alert("Remove this connection from this Mac?", isPresented: $confirmingRemoval) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { session.removeKey() }
        }.onDisappear { login?.cancel(); input = ""; editing = false }
    }

    private var voice: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Choose how to give instructions.").foregroundStyle(muted)
            HStack {
                Text("Voice input")
                Spacer()
                Toggle("Voice input", isOn: Binding(get: { session.voice }, set: { session.setVoice($0) }))
                    .labelsHidden().toggleStyle(.switch)
            }
            Divider()
            HStack {
                Text("Quick command")
                Spacer()
                Text(session.shortcutAvailable ? "⌃ ⌥ Space" : "Shortcut unavailable")
                    .padding(7).background(field, in: RoundedRectangle(cornerRadius: 6))
            }
            Text("Hold for quick use. Start session on Home keeps Free Dive on until you click Stop.")
                .foregroundStyle(muted).lineSpacing(3)
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Access is simulated in this demo.").foregroundStyle(muted)
            ForEach(session.required, id: \.self) { item in
                HStack {
                    Text(item.rawValue)
                    Spacer()
                    if session.available.contains(item) {
                        Label("Allowed", systemImage: "checkmark").foregroundStyle(.mint)
                    } else {
                        Button("Allow") { session.grant(item) }
                    }
                }.frame(height: 26)
                Divider()
            }
        }
    }

    private var next: Page {
        if !session.hasKey { return .provider }
        if session.page == .provider && !session.configured { return .voice }
        if !session.missing.isEmpty { return .permissions }
        return .home
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            if let issue = session.issue {
                VStack(alignment: .leading, spacing: 18) {
                    Text(issue.title).font(.title2.bold())
                    Text(issue.remedy)
                    Text("Capture and microphone are off.").foregroundStyle(muted)
                    Button("Simulate recovery") { session.clear(issue) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(32)
            } else if session.page == .home {
                home
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(session.page.rawValue).font(.system(size: 22, weight: .semibold))
                    switch session.page {
                    case .provider: provider
                    case .voice: voice
                    case .permissions: permissions
                    case .home: EmptyView()
                    }
                    Spacer()
                    Text("Planned sharing · " + session.disclosure)
                        .foregroundStyle(muted).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Divider().padding(.vertical, 7)
                    HStack {
                        if session.configured && !session.connecting {
                            Button("Cancel") { input = ""; editing = false; session.cancelSettings() }.buttonStyle(.plain)
                        }
                        Spacer()
                        Button(next == .home ? (session.configured ? "Done" : "Finish setup") : "Continue") {
                            go(next)
                        }.buttonStyle(Primary()).disabled(next == session.page || session.connecting || !input.isEmpty)
                            .opacity(next == session.page || session.connecting || !input.isEmpty ? 0.45 : 1)
                    }
                }.padding(.horizontal, 32).padding(.top, 38).padding(.bottom, 22)
            }
        }.frame(width: 712, height: 464)
            .background(Color(red: 0.106, green: 0.11, blue: 0.122))
            .environment(\.colorScheme, .dark)
            .onExitCommand { session.stop() }
    }
}
