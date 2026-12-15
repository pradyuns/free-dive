import AppKit
import SwiftUI

if CommandLine.arguments.contains("--check") {
    checkSetup()
    Task { @MainActor in
        do {
            try await checkLoginStorage()
            try await checkLoopback()
            exit(0)
        } catch {
            print("Offline login checks failed.")
            exit(1)
        }
    }
    dispatchMain()
}

let app = NSApplication.shared
if CommandLine.arguments.contains("--check-shortcut") {
    checkShortcut()
    exit(0)
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--screenshots" {
    let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let vault = MemoryKeys()
    let suite = "SetupScreenshots." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    let state = Setup(keys: vault)
    @MainActor func capture(_ name: String, model: Setup? = nil) throws {
        let view = NSHostingView(rootView: SetupView(session: model ?? state, preview: true))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .png, properties: [:])!
            .write(to: directory.appendingPathComponent(name + ".png"))
    }
    try capture("signin")
    store.set("fixture", forKey: "fd.oauth.subject")
    try capture("stale", model: Setup(store: store, keys: vault))
    store.removePersistentDomain(forName: suite)
    vault.values[.chatGPT] = "fixture"
    state.choose(.chatGPT)
    state.setVoice(true)
    state.grantRequired()
    state.save()
    try capture("home")
    state.start()
    try capture("active")
    state.receive(costMicros: 12500, session: state.id)
    try capture("cost")
    for fault in Health.allCases {
        state.simulate(fault)
        try capture(String(describing: fault))
        state.clear(fault)
        state.start()
    }
    state.stop()
    state.openSettings()
    try capture("connected")
    state.navigate(.voice)
    try capture("voice")
    state.navigate(.permissions)
    try capture("permissions")
    state.navigate(.provider)
    for (provider, name) in [(Provider.openAI, "openai"), (.anthropic, "anthropic"), (.openRouter, "openrouter")] {
        state.choose(provider)
        if provider != .openAI { precondition(state.storeKey("fixture")) }
        try capture(name)
    }
    exit(0)
}

if CommandLine.arguments.contains("--check-local") {
    Task { @MainActor in
        do {
            try await checkLocal()
            exit(0)
        } catch {
            print("Local Keychain probe failed")
            exit(1)
        }
    }
    app.run()
}
let checking = CommandLine.arguments.contains("--check-flow")
let preview = checking || CommandLine.arguments.contains("--preview")
let session: Setup
if preview {
    let keys = MemoryKeys()
    keys.values[.chatGPT] = "fixture"
    session = Setup(keys: keys)
    session.setVoice(true)
    session.grantRequired()
    session.save()
} else {
    session = Setup(store: .standard, keys: KeychainKeys())
}

app.setActivationPolicy(.regular)
let menu = NSMenu()
let application = NSMenu()
application.addItem(withTitle: "Quit Free Dive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = application
let edit = NSMenu(title: "Edit")
edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
app.mainMenu = menu
let shortcut = Shortcut()
session.shortcutAvailable = shortcut.install(for: session)
let view = NSHostingView(rootView: SetupView(session: session, preview: preview).ignoresSafeArea())
view.safeAreaRegions = []
view.sizingOptions = []
let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                      styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                      backing: .buffered, defer: false)
window.title = "Free Dive"
window.titleVisibility = .hidden
window.titlebarAppearsTransparent = true
window.appearance = NSAppearance(named: .darkAqua)
window.contentView = view
window.center()
if checking {
    window.display()
    precondition(session.page == .home && session.ready && !session.running)
    let size = view.bounds.size
    session.start()
    precondition(session.running)
    session.stop()
    for page in Page.allCases {
        session.navigate(page)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        precondition(session.page == page && view.bounds.size == size, "expected \(page) \(size), observed \(session.page) \(view.bounds.size)")
    }
    session.navigate(.home)
    precondition(session.ready && !session.running)
    print("Home, native window layout, start, stop and sidebar checks passed.")
    shortcut.uninstall()
    exit(0)
}
window.makeKeyAndOrderFront(nil)
app.activate()
let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                      object: window, queue: .main) { _ in
    MainActor.assumeIsolated {
        session.stop()
        shortcut.uninstall()
    }
    exit(0)
}
app.run()
