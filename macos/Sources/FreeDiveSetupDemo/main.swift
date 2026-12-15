import AppKit
import SwiftUI

if CommandLine.arguments.contains("--check") {
    checkSetup()
    exit(0)
}

let app = NSApplication.shared
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 428, height: 322),
                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Free Dive Setup Demo"

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--screenshots" {
    window.appearance = NSAppearance(named: .aqua)
    let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var state = Setup()
    @MainActor func capture(_ name: String, permissions: Bool = false) throws {
        let view = NSHostingView(rootView: SetupView(session: state, permissions: permissions))
        window.contentView = view
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .jpeg, properties: [.compressionFactor: 0.93])!
            .write(to: directory.appendingPathComponent(name + ".jpg"))
    }
    try capture("welcome")
    state.select(.mail)
    state.setVoice(true)
    try capture("voice")
    state.choose(.relay)
    try capture("local")
    try capture("permissions", permissions: true)
    state.grantRequired()
    try capture("ready", permissions: true)
    state.start()
    try capture("listening")
    state.receive(costMicros: 12500, session: state.id)
    try capture("cost")
    for fault in Health.allCases {
        state.simulate(fault)
        try capture(String(describing: fault))
        state.clear(fault)
        if fault == .privacy { try capture("restart") }
        state.start()
    }
    state.setVoice(false)
    state.start()
    try capture("text")
    exit(0)
}

app.setActivationPolicy(.regular)
window.contentView = NSHostingView(rootView: SetupView(session: Setup()))
window.center()
window.makeKeyAndOrderFront(nil)
app.activate()
let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                      object: window, queue: .main) { _ in exit(0) }
app.run()
