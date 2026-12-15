import AppKit
import SwiftUI

@MainActor
final class DemoController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let session: Setup
    private let shortcut = Shortcut()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false)
    private let strip = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)

    init(session: Setup) { self.session = session }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Free Dive")
        item.button?.toolTip = "Free Dive · Demo"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.animates = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "Free Dive · Demo"
        strip.level = .statusBar
        strip.hidesOnDeactivate = false
        strip.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        strip.backgroundColor = .clear
        strip.isOpaque = false
        strip.hasShadow = true
        session.shortcutAvailable = shortcut.install(for: session)
        route()
        if CommandLine.arguments.contains("--check-flow") {
            Task { await checkFlow() }
        }
    }

    // Use the actual status item, popover and nonactivating panel with a disposable session.
    private func checkFlow() async {
        func settle() async { try? await Task.sleep(for: .milliseconds(120)) }
        await settle()
        precondition(item.button?.image != nil && !window.isVisible && !strip.isVisible)
        toggle()
        await settle()
        precondition(popover.isShown && popover.contentSize.width == 258)
        session.start()
        await settle()
        precondition(strip.isVisible && !strip.isKeyWindow && !window.isVisible && !popover.isShown)
        session.stop()
        await settle()
        precondition(!window.isVisible && !strip.isVisible && !popover.isShown)
        session.press()
        await settle()
        precondition(strip.isVisible)
        session.release()
        await settle()
        precondition(!strip.isVisible)
        print("Returning-user menu bar, Start, Stop and quick-use surfaces passed.")
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        session.stop()
        shortcut.uninstall()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if session.configured && session.settings { session.cancelSettings() }
        else { NSApp.terminate(nil) }
        return false
    }

    @objc private func toggle() {
        if popover.isShown { popover.performClose(nil) }
        else if session.running { session.stop() }
        else if session.surface == .launcher { showLauncher() }
        else { showWindow() }
    }

    private func showLauncher() {
        guard let button = item.button else { return }
        let host = NSHostingController(rootView: Launcher(session: session))
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func showWindow() {
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func route() {
        let surface = withObservationTracking {
            session.surface
        } onChange: { [weak self] in
            Task { @MainActor in self?.route() }
        }
        let wasSetup = window.isVisible && !session.settings
        popover.performClose(nil)
        window.orderOut(nil)
        strip.orderOut(nil)
        switch surface {
        case .setup, .recovery:
            let view: NSView = surface == .setup ? NSHostingView(rootView: SetupView(session: session))
                : NSHostingView(rootView: RecoveryView(session: session))
            window.setContentSize(view.fittingSize)
            window.contentView = view
            showWindow()
        case .launcher:
            if wasSetup { showLauncher() }
        case .strip:
            guard let screen = NSScreen.main else { session.stop(); return }
            let view = NSHostingView(rootView: LiveStrip(session: session))
            let size = view.fittingSize
            let frame = screen.visibleFrame
            strip.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 6,
                                  width: size.width, height: size.height), display: false)
            strip.contentView = view
            strip.orderFrontRegardless()
        }
    }
}
