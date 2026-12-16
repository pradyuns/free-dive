import SwiftUI
import AppKit

struct PilotView: View {
    @ObservedObject var model: Pilot
    private let accent = Color(red: 0.02, green: 0.46, blue: 0.42)
    private var input: Binding<String> {
        Binding(get: { model.command }, set: {
            if model.review || model.busy || !model.proposal.isEmpty || !model.pendingText.isEmpty { model.stop() }
            model.command = $0
        })
    }

    private var examples: [String] {
        switch model.target {
        case .sample: ["Draft a message to Alice saying see you soon", "Send a message to Ben saying hello"]
        case .notes: ["Create a note saying pick up coffee", "New note weekend plans"]
        case .textEdit: ["Draft text hello world", "Scroll down", "Scroll up"]
        case .safari: ["Next tab", "Previous tab", "Scroll down then scroll up"]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "waveform.circle.fill").font(.system(size: 32)).foregroundStyle(accent)
                Text("Free Dive").font(.title.bold())
                Spacer()
                if model.watching { Label("Window watch", systemImage: "eye.fill").foregroundStyle(.orange) }
                Label(model.remote ? "OpenRouter" : model.startingMic ? "Starting mic…" : model.listening ? "Listening" : model.busy ? "Working locally" : "Mic off",
                      systemImage: model.startingMic || model.listening ? "mic.fill" : "lock.fill")
                    .foregroundStyle(model.startingMic || model.listening ? Color.orange : Color.secondary)
            }
            Picker("Target", selection: Binding(get: { model.target }, set: { model.choose($0) })) {
                ForEach(PilotTarget.allCases, id: \.self) { target in Text(target.rawValue).tag(target) }
            }.pickerStyle(.segmented).labelsHidden()
            Text(model.target == .sample ? "Simulation · Only the sample conversation can change."
                 : model.target == .notes ? "Review the text, then create a new Apple Note. No connection needed."
                 : "Real window · Run or Finish can navigate the connected app. Escape stops the next step.")
                .foregroundStyle(.secondary)
            HStack {
                TextField(examples[0], text: input)
                    .textFieldStyle(.roundedBorder).onSubmit { model.submit() }
                    .disabled(model.busy)
                Button("Run") { model.submit() }.disabled(model.command.isEmpty || model.busy)
                Button(model.listening ? "Finish" : "Speak") {
                    if model.listening { model.finish() } else { model.listen() }
                }.disabled(model.busy && !model.listening)
                Button("Stop") { model.stop() }.keyboardShortcut(.cancelAction)
            }.controlSize(.large)
            HStack {
                Text("Try").foregroundStyle(.secondary)
                ForEach(examples, id: \.self) { example in
                    Button(model.target == .sample ? (example.hasPrefix("Draft") ? "Draft to Alice" : "Send to Ben") : example) { input.wrappedValue = example }
                }
            }.disabled(model.busy)
            VStack(alignment: .leading, spacing: 7) {
                Text("LAST REQUEST").font(.caption.bold()).foregroundStyle(.secondary)
                Text(model.finalText.isEmpty ? "No request yet" : model.finalText).lineLimit(2)
                Text(model.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.target != .sample {
                ScrollView {
                    DesktopPanel(model: model).id(model.target)
                }
            } else {
                Divider()
                HStack {
                    Text("Sample conversation").font(.headline)
                    Spacer()
                    Text("Simulated sends  \(model.sendCount)").monospacedDigit().foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Label(model.message.thread.isEmpty ? "No contact selected" : model.message.thread.capitalized,
                          systemImage: "person.crop.circle.fill").font(.title3.weight(.medium))
                    ScrollView {
                        Text(model.message.body.isEmpty ? "No draft" : model.message.body)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }.frame(height: 68)
                    if model.review {
                        HStack {
                            Button("Cancel") { model.stop() }
                            Spacer()
                            Button("Simulate send to " + model.message.thread.capitalized) { model.approve() }
                                .buttonStyle(.borderedProminent).tint(accent)
                        }
                    }
                }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 14))
                if let sent = model.sent {
                    Text("Last simulation · \(sent.thread.capitalized) — \(sent.body)").lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.remote ? "Sharing request text" : "Local by default").fontWeight(.semibold)
                    Text("No audio, images, or request text in logs.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.marked ? "Marked" : "Mark issue") { model.markIssue() }
                    .disabled(!model.logging || model.marked)
                Button(model.logging ? "Show log" : "Log unavailable") {
                    NSWorkspace.shared.activateFileViewerSelecting([model.log])
                }.disabled(!model.logging)
            }
        }.padding(28).frame(width: 680, height: 680, alignment: .topLeading)
    }
}

@MainActor
final class PilotWindow: NSObject, NSWindowDelegate, NSApplicationDelegate {
    let model: Pilot
    let window: NSWindow
    init(model: Pilot) {
        self.model = model
        window = NSWindow(contentViewController: NSHostingController(rootView: PilotView(model: model)))
        super.init()
        window.title = "Free Dive · Pilot"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("pilot-window-check") {
            window.contentView?.layoutSubtreeIfNeeded()
            precondition(window.contentView != nil && !window.isVisible)
            model.command = "Draft a message to Alice saying sample"
            model.submit()
            precondition(model.message == Message(thread: "alice", body: "sample") && !model.review)
            print("Bundled window and local bridge passed")
            NSApp.terminate(nil)
            return
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func windowDidResignKey(_ notification: Notification) {
        if model.watching { model.stopVisual() }
        if !model.creating && !model.checkingAccess && (model.busy || model.review || !model.proposal.isEmpty || !model.pendingText.isEmpty) {
            model.stop()
        }
    }
    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }
}

@MainActor
func launchPilot(path: String) throws {
    let app = NSApplication.shared
    let check = CommandLine.arguments.contains("pilot-window-check")
    app.setActivationPolicy(check ? .prohibited : .regular)
    let stream = ProcessInfo.processInfo.environment["FD_PILOT_UI_TEST"] == "1" ? "PilotTests" : "Pilot"
    let directory = check ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FreeDive/" + stream)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let model = try Pilot(path: path, log: directory.appendingPathComponent(UUID().uuidString + ".jsonl"))
    if check { try FileManager.default.removeItem(at: model.log); try FileManager.default.removeItem(at: directory) }
    let controller = PilotWindow(model: model)
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}
