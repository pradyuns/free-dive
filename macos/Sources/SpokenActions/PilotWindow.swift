import SwiftUI
import AppKit

@MainActor
final class PilotWindow: NSObject, NSWindowDelegate, NSApplicationDelegate {
    let model: Pilot
    let window: NSWindow
    init(model: Pilot) {
        self.model = model
        window = NSWindow(contentViewController: NSHostingController(rootView: PilotView(model: model)))
        super.init()
        window.title = "Free Dive"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 720, height: 650))
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        model.pilotWindow = window
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("pilot-window-check") {
            window.contentView?.layoutSubtreeIfNeeded()
            precondition(window.contentView != nil && !window.isVisible)
            model.choose(.sample)
            model.command = "Draft a message to Alice saying sample"
            model.submit()
            precondition(model.message == Message(thread: "alice", body: "sample") && !model.review)
            print("Bundled window and local bridge passed")
            NSApp.terminate(nil)
            return
        }
        #if FD_LIVE_FIXTURES
        LiveTrial.current?.configure(model, window: window)
        #endif
        if ProcessInfo.processInfo.environment["FD_PILOT_UI_TEST"] != "1",
           !CommandLine.arguments.contains("pilot-fixture") {
            model.restoreShortcutPreference()
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func windowDidResignKey(_ notification: Notification) {
        model.resignFocus()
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
    let model = try Pilot(path: path, log: directory.appendingPathComponent(UUID().uuidString + ".jsonl"),
                          warmInBackground: !check)
    if check { try FileManager.default.removeItem(at: model.log); try FileManager.default.removeItem(at: directory) }
    let controller = PilotWindow(model: model)
    let menu = PilotMenu.make()
    if check { PilotMenu.check(menu) } else { app.mainMenu = menu }
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}
