import AppKit
import SwiftUI

struct PilotView: View {
    @ObservedObject var model: Pilot
    private let accent = Color(nsColor: .systemTeal)
    @FocusState private var typing: Bool
    @State private var showAccess = false

    private var examples: [(String, String)] {
        switch model.target {
        case .home: [
            ("New note", "Create a note saying pick up coffee"),
            ("New document", "Create a document saying Weekend plans"),
            ("Draft email", "Email alex@example.com saying hello"),
            ("Switch tabs", "Next tab in Safari")
        ]
        case .sample: [
            ("Draft to Alice", "Draft a message to Alice saying see you soon"),
            ("Send to Ben", "Send a message to Ben saying hello")
        ]
        case .notes: [
            ("Create a note saying pick up coffee", "Create a note saying pick up coffee"),
            ("New note weekend plans", "New note weekend plans")
        ]
        case .textEdit: [
            ("Draft text hello world", "Draft text hello world"),
            ("Scroll down", "Scroll down"), ("Scroll up", "Scroll up")
        ]
        case .safari: [
            ("Next tab", "Next tab"), ("Previous tab", "Previous tab"),
            ("Scroll down then scroll up", "Scroll down then scroll up"),
            ("Scroll down", "Scroll down"), ("Scroll up", "Scroll up")
        ]
        case .compose: [
            ("Draft email", "Email alex@example.com saying hello"),
            ("Draft message", "Message +12025550124 saying hello")
        ]
        }
    }

    private var activity: String {
        if model.startingHelper { return "Starting local checks…" }
        if model.remote { return "OpenRouter" }
        if model.startingMic { return "Starting mic…" }
        if model.listening { return "Listening" }
        if model.busy { return "Working locally" }
        return "Mic off"
    }

    private var speak: some View {
        Button(model.listening ? "Finish" : "Speak") {
            if model.listening { model.finish() } else { model.listen() }
        }.disabled((model.busy && !model.listening) || model.creating)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "waveform.circle.fill").font(.system(size: 34)).foregroundStyle(accent)
                Text("Free Dive").font(.title.bold())
                Spacer()
                if model.watching { Label("Window watch", systemImage: "eye.fill").foregroundStyle(.orange) }
                if model.busy && !model.listening { ProgressView().controlSize(.small) }
                Label(activity, systemImage: model.startingMic || model.listening ? "mic.fill" : model.remote ? "network" : "mic.slash")
                    .foregroundStyle(model.startingMic || model.listening ? Color.orange : Color.secondary)
                Button("Stop") { model.stop() }.keyboardShortcut(.cancelAction)
            }
            Picker("Target", selection: Binding(get: { model.target }, set: { model.choose($0) })) {
                ForEach(PilotTarget.allCases, id: \.self) { target in Text(target.rawValue).tag(target) }
            }.pickerStyle(.segmented).labelsHidden().disabled(model.creating || model.startingHelper)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField(model.target == .home ? "What would you like to do?" : examples[0].1,
                              text: Binding(get: { model.command }, set: { model.replaceCommand($0) }))
                        .textFieldStyle(.roundedBorder).focused($typing).onSubmit { run() }
                        .accessibilityIdentifier("command")
                        .disabled(model.busy || model.creating)
                    Button("Run") { run() }.disabled(model.command.isEmpty || model.busy || model.creating)
                        .buttonStyle(.borderedProminent)
                    #if FD_LIVE_FIXTURES
                    if let trial = LiveTrial.current, trial.speechFile != nil {
                        Button("Play test voice") { Task { trial.play(model) } }.disabled(model.busy)
                    } else { speak }
                    #else
                    speak
                    #endif
                }.controlSize(.large).disabled(model.startingHelper)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text("Try").foregroundStyle(.secondary)
                        ForEach(examples, id: \.0) { title, example in
                            Button(title) { model.replaceCommand(example); typing = true }
                        }
                    }.controlSize(.small).disabled(model.busy || model.creating)
                }.fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                if !model.finalText.isEmpty {
                    HStack {
                        Text(verbatim: model.finalText).font(.headline).lineLimit(2)
                        Spacer(minLength: 8)
                        Button("Edit request") { model.editRequest(); typing = true }
                            .controlSize(.small).disabled(model.busy || model.creating)
                    }
                }
                Text(model.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status")
            }
            ScrollView {
                if model.target == .sample {
                    SamplePanel(model: model)
                } else {
                    DesktopPanel(model: model).id(model.target)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                Toggle("Finish after a pause", isOn: $model.automaticFinish)
                    .disabled(model.busy).help("After Speak, finish one command after about 1.6 seconds of quiet. Review navigation before it runs.")
                Spacer()
                Toggle("Hold ⌃⌥Space to speak", isOn: Binding(
                    get: { model.shortcutEnabled }, set: { model.setShortcut($0) }))
                    .disabled(model.busy).help("Hold from Safari or TextEdit to use its current window. Free Dive remembers this setting. Spoken tab changes require review.")

            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Label(model.remote ? "Sharing request text" : "Local by default",
                          systemImage: model.remote ? "network" : "lock.shield").fontWeight(.medium)
                    Text("Logs omit speech, images and request text.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("This Mac") { showAccess.toggle() }
                    .popover(isPresented: $showAccess) { PilotAccessPanel() }
                    .disabled(model.busy)
                Button(model.marked ? "Marked" : "Mark issue") { model.markIssue() }
                    .disabled(!model.logging || model.marked)
                Button(model.logging ? "Show log" : "Log unavailable") {
                    NSWorkspace.shared.activateFileViewerSelecting([model.log])
                }.disabled(!model.logging)
            }
        }.padding(24).frame(minWidth: 648, idealWidth: 720, minHeight: 590, idealHeight: 650, alignment: .topLeading)
    }

    private func run() {
        guard !model.command.isEmpty, !model.busy, !model.creating, !model.startingHelper else { return }
        model.submit()
    }
}
