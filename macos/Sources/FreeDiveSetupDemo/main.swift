import AppKit
import SwiftUI

if CommandLine.arguments.contains("--check") {
    checkSetup()
    exit(0)
}

let app = NSApplication.shared
if CommandLine.arguments.contains("--check-shortcut") {
    checkShortcut()
    exit(0)
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--screenshots" {
    let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let state = Setup()
    @MainActor func capture<V: View>(_ name: String, _ content: V) throws {
        let view = NSHostingView(rootView: content.environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .jpeg, properties: [.compressionFactor: 0.95])!
            .write(to: directory.appendingPathComponent(name + ".jpg"))
    }
    try capture("welcome", SetupView(session: state))
    try capture("preferences", SetupView(session: state, page: .preferences))
    state.setVoice(true)
    try capture("voice", SetupView(session: state, page: .preferences))
    state.choose(.relay)
    try capture("permissions", SetupView(session: state, page: .permissions))
    state.grantRequired()
    state.save()
    try capture("ready", Launcher(session: state))
    state.start()
    try capture("listening", LiveStrip(session: state))
    state.receive(costMicros: 12500, session: state.id)
    try capture("cost", LiveStrip(session: state))
    for fault in Health.allCases {
        state.simulate(fault)
        try capture(String(describing: fault), RecoveryView(session: state))
        state.clear(fault)
        state.start()
    }
    state.stop()
    state.openSettings()
    try capture("settings", SetupView(session: state))
    state.setVoice(false)
    state.save()
    state.start()
    try capture("text", LiveStrip(session: state))
    exit(0)
}

app.setActivationPolicy(.accessory)
let checkFlow = CommandLine.arguments.contains("--check-flow")
let session = Setup(store: checkFlow ? nil : .standard)
if checkFlow {
    session.grantRequired()
    session.save()
}
let controller = DemoController(session: session)
app.delegate = controller
app.run()
