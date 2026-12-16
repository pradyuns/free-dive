// Requires an explicitly compiled integration app and permission for one
// disposable item. Never launch the ordinary app for this check.
import AppKit
import ApplicationServices

struct TrialFailure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

func read(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
    return value
}

func wait<T>(_ seconds: Int, _ failure: String, _ body: () -> T?) throws -> T {
    let deadline = ContinuousClock.now + .seconds(seconds)
    repeat {
        if let result = body() { return result }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    } while ContinuousClock.now < deadline
    throw TrialFailure(failure)
}

func verifyAndClose(_ text: String) throws {
    let editors = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit")
    guard editors.count == 1, let process = editors.first else { throw TrialFailure("TextEdit unavailable") }
    let app = AXUIElementCreateApplication(process.processIdentifier)
    func matches(_ window: AXUIElement) -> Bool {
        var location: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXDocument" as CFString, &location) == .noValue,
              let current = read(app, "AXMainWindow"), CFGetTypeID(current) == AXUIElementGetTypeID(),
              CFEqual(current, window), (read(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { return false }
        var pending = [window], fields = [AXUIElement](), budget = 180
        while let node = pending.popLast() {
            guard budget > 0 else { return false }
            budget -= 1
            if (read(node, "AXRole") as? String) == "AXTextArea" { fields.append(node); continue }
            pending += read(node, "AXChildren") as? [AXUIElement] ?? []
        }
        guard fields.count == 1, let field = fields.first,
              (read(field, "AXNumberOfCharacters") as? Int) == text.utf16.count,
              let value = read(field, "AXValue") as? String else { return false }
        return value.utf8.elementsEqual(text.utf8)
    }
    let window = try wait(4, "TextEdit did not display verified test item") { () -> AXUIElement? in
        guard let raw = read(app, "AXMainWindow"), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let w = raw as! AXUIElement
        return matches(w) ? w : nil
    }
    guard let button = read(window, "AXCloseButton"), CFGetTypeID(button) == AXUIElementGetTypeID(), matches(window),
          AXUIElementPerformAction(button as! AXUIElement, "AXPress" as CFString) == .success else {
        throw TrialFailure("Test window changed before close")
    }
    _ = try wait(4, "Test window did not close") { () -> Bool? in
        guard let windows = read(app, "AXWindows") as? [AXUIElement] else { return nil }
        return windows.contains { CFEqual($0, window) } ? nil : true
    }
}

@MainActor
func check(mode: String, app: URL) throws {
    guard mode == "note" || mode == "document", AXIsProcessTrusted() else {
        throw TrialFailure("Use note or document. Runner needs existing Accessibility permission.")
    }
    let tag = UUID().uuidString
    let content = "Free Dive test " + tag
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.arguments = ["pilot-fixture", mode, tag]
    config.environment = ["FD_PILOT_UI_TEST": "1"]
    final class Launch: @unchecked Sendable {
        private let lock = NSLock()
        private var value: NSRunningApplication?
        func put(_ app: NSRunningApplication?) { lock.withLock { value = app } }
        func get() -> NSRunningApplication? { lock.withLock { value } }
    }
    let launched = Launch()
    NSWorkspace.shared.openApplication(at: app, configuration: config) { app, _ in launched.put(app) }
    let instance = try wait(6, "Unable to launch isolated fixture") { launched.get() }
    let root = AXUIElementCreateApplication(instance.processIdentifier)
    func window() -> AXUIElement? {
        guard !instance.isTerminated, let windows = read(root, "AXWindows") as? [AXUIElement] else { return nil }
        return windows.first { (read($0, "AXTitle") as? String) == content }
    }
    let owned = try wait(8, "Missing fixture window. Check Automation authorization.") { window() }
    defer {
        if let current = window(), CFEqual(owned, current) { instance.terminate() }
    }
    func find(_ title: String, enabledButton: Bool = false, staticText: Bool = false) -> AXUIElement? {
        guard let current = window(), CFEqual(owned, current) else { return nil }
        var pending = [current]
        var budget = 240
        while let node = pending.popLast(), budget > 0 {
            budget -= 1
            let role = read(node, "AXRole") as? String
            if staticText && role != "AXStaticText" {
                pending += read(node, "AXChildren") as? [AXUIElement] ?? []
                continue
            }
            if !enabledButton || (role == "AXButton" && (read(node, "AXEnabled") as? Bool) == true) {
                if ["AXTitle", "AXValue", "AXDescription"].contains(where: { (read(node, $0) as? String) == title }) {
                    return node
                }
            }
            pending += read(node, "AXChildren") as? [AXUIElement] ?? []
        }
        return nil
    }
    func press(_ name: String) throws {
        let button = try wait(5, "Missing control " + name) { find(name, enabledButton: true) }
        guard AXUIElementPerformAction(button, "AXPress" as CFString) == .success else {
            throw TrialFailure("Fixture failed to press " + name)
        }
    }
    let request = (mode == "note" ? "Create a note saying " : "Create a document saying ") + content
    let create = mode == "note" ? "Create note" : "Create document"
    let targetName = mode == "note" ? "Notes" : "TextEdit"
    guard find(request) != nil, find(create, enabledButton: true) == nil else { throw TrialFailure("Initial state mismatch") }
    try press("Run")
    _ = try wait(5, "No reviewed draft") { find(create, enabledButton: true) }
    guard find(content, staticText: true) != nil, find(request, staticText: true) != nil else { throw TrialFailure("Preview mismatch") }
    let start = ContinuousClock.now
    try press(create)
    print("One creation requested. Fixture label", content)
    _ = try wait(30, "Creation or cleanup unverified. Check the test item. Do not retry.") {
        find("Created and verified in " + targetName + ".")
    }
    guard find(create, enabledButton: true) == nil else { throw TrialFailure("Creation still armed") }
    let elapsed = start.duration(to: .now)
    if mode == "document" { try verifyAndClose(content) }
    print("PASS", targetName, "creation, exact content and cleanup", elapsed)
}

do {
    guard CommandLine.arguments.count == 3 else { throw TrialFailure("Usage: LiveCreation note|document TEST_BUNDLE") }
    try MainActor.assumeIsolated {
        try check(mode: CommandLine.arguments[1], app: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
} catch {
    print(error)
    exit(1)
}
