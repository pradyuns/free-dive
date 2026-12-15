import SwiftUI
import AppKit

struct PilotView: View {
    @ObservedObject var model: Pilot
    private let accent = Color(red: 0.02, green: 0.46, blue: 0.42)
    private var input: Binding<String> {
        Binding(get: { model.command }, set: {
            if model.review || model.busy { model.stop() }
            model.command = $0
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "waveform.circle.fill").font(.system(size: 32)).foregroundStyle(accent)
                Text("Free Dive").font(.title.bold())
                Spacer()
                Label(model.startingMic ? "Starting mic…" : model.listening ? "Listening" : model.busy ? "Working locally" : "Mic off",
                      systemImage: model.startingMic || model.listening ? "mic.fill" : "lock.fill")
                    .foregroundStyle(model.startingMic || model.listening ? Color.orange : Color.secondary)
            }
            Text("Local test · Only the sample conversation below can change.").foregroundStyle(.secondary)
            HStack {
                TextField("Draft a message to Alice saying see you soon", text: input)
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
                ForEach(["Draft a message to Alice saying see you soon", "Send a message to Ben saying hello"], id: \.self) { example in
                    Button(example.hasPrefix("Draft") ? "Draft to Alice" : "Send to Ben") { input.wrappedValue = example }
                }
            }.disabled(model.busy)
            VStack(alignment: .leading, spacing: 7) {
                Text("LAST REQUEST").font(.caption.bold()).foregroundStyle(.secondary)
                Text(model.finalText.isEmpty ? "No request yet" : model.finalText).lineLimit(2)
                Text(model.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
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
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("On this Mac only").fontWeight(.semibold)
                    Text("No screen capture or cloud calls. No message text in logs.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.marked ? "Marked" : "Mark issue") { model.markIssue() }
                    .disabled(!model.logging || model.marked)
                Button(model.logging ? "Show log" : "Log unavailable") {
                    NSWorkspace.shared.activateFileViewerSelecting([model.log])
                }.disabled(!model.logging)
            }
        }.padding(28).frame(width: 680, height: 610, alignment: .topLeading)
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
        window.title = "Free Dive · Local test"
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
        if !model.checkingAccess && (model.busy || model.review) { model.stop() }
    }
    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }
}

@MainActor
func launchPilot(path: String) throws {
    let app = NSApplication.shared
    let check = CommandLine.arguments.contains("pilot-window-check")
    app.setActivationPolicy(check ? .prohibited : .regular)
    let directory = check ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FreeDive/Pilot")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let model = try Pilot(path: path, log: directory.appendingPathComponent(UUID().uuidString + ".jsonl"))
    if check { try FileManager.default.removeItem(at: model.log); try FileManager.default.removeItem(at: directory) }
    let controller = PilotWindow(model: model)
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}
