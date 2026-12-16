// swiftc macos/Tests/LiveDocument.swift -o LiveDocument
// LiveDocument /path/to/Free\ Dive\ Local.app
// Requires a running TextEdit and existing grants. Never retry a failed action.
import AppKit
import ApplicationServices
import CryptoKit
import Security

struct Failure: Error {
    let code: String
    init(_ code: String) { self.code = code }
}

func wait<T>(_ seconds: Int, _ code: String, _ check: () throws -> T?) throws -> T {
    let deadline = ContinuousClock.now + .seconds(seconds)
    repeat {
        if let result = try check() { return result }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    } while ContinuousClock.now < deadline
    throw Failure(code)
}

func ready(_ output: String) -> Bool {
    let rows = output.split(separator: "\n")
    let names = ["Microphone", "On-device US English", "Window control",
                 "Optional window watch", "Create in Notes", "Create in TextEdit"]
    return rows.count == names.count && zip(rows, names).allSatisfy { $0.hasPrefix($1 + " ") }
        && rows.last == "Create in TextEdit Ready"
}

// NSWorkspace does not expose stdout redirection. open uses LaunchServices
// with the bundle's own TCC identity, including for this status-only launch.
func preflight(_ bundle: URL) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false,
                              attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: directory) }
    let output = directory.appendingPathComponent("status")
    guard files.createFile(atPath: output.path, contents: nil) else { throw Failure("E_OUTPUT") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = ["-n", "-W", "-g", "--stdout", output.path, "--stderr", "/dev/null",
                         "-a", bundle.path, "--args", "pilot-access-check"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    _ = try wait(20, "E_PREFLIGHT_TIMEOUT") { process.isRunning ? nil : true }
    guard process.terminationStatus == 0, ready(try String(contentsOf: output, encoding: .utf8))
    else { throw Failure("E_AUTOMATION") }
}

func checkSignatureFlags(_ executable: URL) throws {
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess,
          let code, SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                                 &info) == errSecSuccess,
          let fields = info as? [String: Any], let flags = fields[kSecCodeInfoFlags as String] as? UInt32
    else { throw Failure("E_SIGNING_INFO") }
    // Plain local ad hoc builds do not opt into hardened runtime.
    let rights = fields[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
    if flags & 0x10000 != 0 && rights?["com.apple.security.automation.apple-events"] as? Bool != true {
        throw Failure("E_ENTITLEMENT")
    }
}

func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &raw) == .success else { return nil }
    return raw
}

func element(_ node: AXUIElement, _ key: String) throws -> AXUIElement {
    guard let raw = read(node, key), CFGetTypeID(raw) == AXUIElementGetTypeID()
    else { throw Failure("E_ELEMENT") }
    return raw as! AXUIElement
}

func windows(_ app: NSRunningApplication) throws -> [AXUIElement] {
    guard !app.isTerminated,
          let list = read(AXUIElementCreateApplication(app.processIdentifier), "AXWindows") as? [AXUIElement]
    else { throw Failure("E_WINDOWS") }
    return list
}

func owned(_ node: AXUIElement, by app: NSRunningApplication) throws {
    var pid: pid_t = 0
    guard !app.isTerminated, AXUIElementGetPid(node, &pid) == .success, pid == app.processIdentifier
    else { throw Failure("E_OWNER") }
}

struct Controls {
    var buttons = [AXUIElement]()
    var fields = [AXUIElement]()
    var labels = [AXUIElement]()

    init(_ window: AXUIElement, _ app: NSRunningApplication, editor: Bool = false) throws {
        guard read(window, "AXSubrole") as? String == "AXStandardWindow",
              read(window, "AXModal") as? Bool == false,
              read(window, "AXMinimized") as? Bool == false else { throw Failure("E_WINDOW") }
        var sheets: CFTypeRef?
        switch AXUIElementCopyAttributeValue(window, "AXSheets" as CFString, &sheets) {
        case .success:
            guard (sheets as? [AXUIElement])?.isEmpty == true else { throw Failure("E_PROMPT") }
        case .attributeUnsupported, .noValue: break // Also reject sheets in AXChildren below.
        default: throw Failure("E_SHEETS")
        }
        var pending = [window], budget = 300
        while let node = pending.popLast() {
            try owned(node, by: app)
            guard budget > 0, let role = read(node, "AXRole") as? String else { throw Failure("E_TREE") }
            budget -= 1
            switch role {
            case "AXSheet", "AXDialog", "AXPopover", "AXAlert": throw Failure("E_PROMPT")
            case "AXTextArea", "AXTextField":
                if role == (editor ? "AXTextArea" : "AXTextField") { fields.append(node) }
                continue
            case "AXButton": buttons.append(node)
            case "AXStaticText": labels.append(node)
            default: break
            }
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(node, "AXChildren" as CFString, &raw) {
            case .success:
                guard let children = raw as? [AXUIElement] else { throw Failure("E_CHILDREN") }
                pending += children
            case .attributeUnsupported, .noValue: break
            default: throw Failure("E_CHILDREN")
            }
        }
    }

    func button(_ name: String) throws -> AXUIElement? {
        let matches = buttons.filter { node in
            ["AXTitle", "AXDescription", "AXValue"].contains { read(node, $0) as? String == name }
        }
        guard matches.count <= 1 else { throw Failure("E_DUPLICATE") }
        return matches.first
    }

    func shows(_ text: String) -> Bool {
        labels.filter { node in
            ["AXValue", "AXTitle", "AXDescription"].contains {
                (read(node, $0) as? String)?.utf8.elementsEqual(text.utf8) == true
            }
        }.count == 1
    }
}

func press(_ node: AXUIElement, _ app: NSRunningApplication, _ code: String) throws {
    try owned(node, by: app)
    guard app.isActive, read(node, "AXEnabled") as? Bool == true,
          AXUIElementPerformAction(node, "AXPress" as CFString) == .success else { throw Failure(code) }
}

// Compare identities only. Never traverse existing TextEdit windows.
func additions<T: Equatable>(_ old: [T], _ current: [T]) throws -> [T] {
    let new = current.filter { !old.contains($0) }
    guard old.allSatisfy(current.contains), current.count == old.count + new.count, new.count <= 1
    else { throw Failure("E_WINDOW_CHANGE") }
    return new
}

struct Editor {
    let app: NSRunningApplication
    let before: [AXUIElement]

    static func running() throws -> NSRunningApplication {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit")
        guard apps.count == 1, let app = apps.first,
              app.bundleURL?.path == "/System/Applications/TextEdit.app" else { throw Failure("E_TEXTEDIT") }
        return app
    }

    init() throws {
        app = try Self.running()
        before = try windows(app)
    }

    func added() throws -> AXUIElement? {
        guard try Self.running() == app else { throw Failure("E_EDITOR_CHANGED") }
        return try additions(before, windows(app)).first
    }

    func verifiedClose(_ window: AXUIElement, _ text: String) throws -> AXUIElement {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var location: CFTypeRef?
        guard try added() == window, app.isActive, try element(root, "AXMainWindow") == window,
              AXUIElementCopyAttributeValue(window, "AXDocument" as CFString, &location) == .noValue
        else { throw Failure("E_UNSAVED") }
        let close = try element(window, "AXCloseButton")
        guard read(close, "AXSubrole") as? String == "AXCloseButton",
              try element(close, "AXWindow") == window else { throw Failure("E_CLOSE_TARGET") }
        let edited = [window, close].compactMap { read($0, "AXEdited") as? Bool }
        guard edited.contains(false), !edited.contains(true) else { throw Failure("E_EDITED") }
        let fields = try Controls(window, app, editor: true).fields
        guard fields.count == 1, let field = fields.first,
              read(field, "AXNumberOfCharacters") as? Int == text.utf16.count,
              let value = read(field, "AXValue") as? String, value.utf8.elementsEqual(text.utf8)
        else { throw Failure("E_CONTENT") }
        return close
    }

    func clean(_ text: String) throws {
        guard let window = try added() else { throw Failure("E_NO_NEW_WINDOW") }
        let close = try verifiedClose(window, text)
        guard try verifiedClose(window, text) == close else { throw Failure("E_CHANGED") }
        try press(close, app, "E_CLOSE")
        _ = try wait(4, "E_CLOSE_PENDING") { () -> Bool? in
            guard let remaining = try added() else { return true }
            guard remaining == window else { throw Failure("E_CHANGED") }
            if let sheets = read(window, "AXSheets") as? [AXUIElement], !sheets.isEmpty {
                throw Failure("E_PROMPT")
            }
            return nil
        }
    }
}

final class Launch: @unchecked Sendable {
    private let lock = NSLock()
    private var instance: NSRunningApplication?
    func put(_ app: NSRunningApplication?) { lock.withLock { instance = app } }
    func get() -> NSRunningApplication? { lock.withLock { instance } }
}

func run(_ bundle: URL) throws {
    let id = "app.freedive.localpilot"
    let executable = bundle.appendingPathComponent("Contents/MacOS/FreeDiveLocal")
    guard let package = Bundle(url: bundle), package.bundleIdentifier == id,
          package.executableURL?.resolvingSymlinksInPath().path == executable.path,
          package.url(forAuxiliaryExecutable: "spoken_intent")?.resolvingSymlinksInPath().path
              == bundle.appendingPathComponent("Contents/MacOS/spoken_intent").path
    else { throw Failure("E_BUNDLE") }
    let digest = try SHA256.hash(data: Data(contentsOf: executable))
    print("SHA256", digest.map { String(format: "%02x", $0) }.joined())
    try checkSignatureFlags(executable)
    guard AXIsProcessTrusted() else { throw Failure("E_ACCESSIBILITY") }
    let editor = try Editor()
    try preflight(bundle)
    let prior = NSWorkspace.shared.runningApplications.map(\.processIdentifier)
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.environment = ["FD_PILOT_UI_TEST": "1"]
    config.promptsUserIfNeeded = false
    let launch = Launch()
    NSWorkspace.shared.openApplication(at: bundle, configuration: config) { app, error in
        if error == nil { launch.put(app) }
    }
    let app = try wait(8, "E_LAUNCH") { launch.get() }
    guard app.bundleIdentifier == id, app.bundleURL?.resolvingSymlinksInPath().path == bundle.path,
          app.executableURL?.resolvingSymlinksInPath().path == executable.path, !prior.contains(app.processIdentifier)
    else { throw Failure("E_INSTANCE") }
    defer { if !app.isTerminated { app.terminate() } }
    let window = try wait(8, "E_START") { () -> AXUIElement? in
        guard app.isFinishedLaunching, app.isActive else { return nil }
        let list = try windows(app)
        guard !list.isEmpty else { return nil }
        guard list.count == 1, read(list[0], "AXTitle") as? String == "Free Dive"
        else { throw Failure("E_TITLE") }
        return list[0]
    }
    func controls() throws -> Controls {
        guard try windows(app) == [window] else { throw Failure("E_INSTANCE_WINDOW") }
        return try Controls(window, app)
    }
    let text = "Free Dive test " + UUID().uuidString
    let request = "Create a document saying " + text
    let create = "Create document"
    let field = try wait(5, "E_FIELD_READY") { () -> AXUIElement? in
        let initial = try controls()
        guard initial.fields.count == 1, let field = initial.fields.first,
              read(field, "AXEnabled") as? Bool == true else { return nil }
        guard read(field, "AXValue") as? String == "", try initial.button(create) == nil,
              let run = try initial.button("Run"), read(run, "AXEnabled") as? Bool == false,
              app.isActive else { throw Failure("E_INITIAL_STATE") }
        return field
    }
    if read(field, "AXFocused") as? Bool != true {
        guard AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue) == .success
        else { throw Failure("E_FOCUS") }
        _ = try wait(2, "E_FOCUS_PENDING") { read(field, "AXFocused") as? Bool == true ? true : nil }
    }
    guard app.isActive, try controls().fields == [field], read(field, "AXValue") as? String == "",
          AXUIElementSetAttributeValue(field, "AXValue" as CFString, request as CFString) == .success
    else { throw Failure("E_INPUT") }
    let submit = try wait(4, "E_BINDING") { () -> AXUIElement? in
        let ui = try controls()
        guard ui.fields == [field], read(field, "AXValue") as? String == request,
              try ui.button(create) == nil else { throw Failure("E_REQUEST") }
        guard let button = try ui.button("Run"), read(button, "AXEnabled") as? Bool == true else { return nil }
        return button
    }
    guard try editor.added() == nil else { throw Failure("E_BASELINE") }
    try press(submit, app, "E_RUN")
    let confirm = try wait(5, "E_REVIEW") { () -> AXUIElement? in
        let ui = try controls()
        guard let button = try ui.button(create) else { return nil }
        guard ui.shows(request), ui.shows(text) else { throw Failure("E_PREVIEW") }
        return button
    }
    guard try editor.added() == nil, try SHA256.hash(data: Data(contentsOf: executable)) == digest
    else { throw Failure("E_CHANGED") }
    let reviewed = try controls()
    guard try reviewed.button(create) == confirm, reviewed.shows(request), reviewed.shows(text)
    else { throw Failure("E_REVIEW_CHANGED") }
    print("CREATE_ATTEMPT")
    try press(confirm, app, "E_CREATE")
    _ = try wait(30, "E_UNVERIFIED") { () -> Bool? in
        let ui = try controls()
        guard ui.shows("Created and verified in TextEdit.") else { return nil }
        guard try ui.button(create) == nil, ui.shows(request) else { throw Failure("E_RESULT") }
        return true
    }
    print("CREATE_VERIFIED")
    try editor.clean(text)
    print("CLOSE_VERIFIED")
}

#if LIVE_DOCUMENT_OFFLINE
let report = """
Microphone Access off
On-device US English Unavailable
Window control Permission needed
Optional window watch Permission needed
Create in Notes Access off
Create in TextEdit Ready
"""
precondition(ready(report))
precondition(!ready(report + "\nCreate in TextEdit Ready"))
precondition(!ready(report.replacingOccurrences(of: "Ready", with: "Permission needed")))
precondition(!ready("Create in TextEdit Ready"))
precondition((try? additions([1, 2], [2, 1])) == [])
precondition((try? additions([1, 2], [3, 2, 1])) == [3])
precondition((try? additions([1, 2], [1, 3])) == nil)
precondition((try? additions([1], [2, 1, 3])) == nil)
precondition((try? additions([1], [1, 1])) == nil)
print("OFFLINE_PASS")
#else
do {
    guard CommandLine.arguments.count == 2 else { throw Failure("E_USAGE") }
    try run(URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath())
} catch {
    print((error as? Failure)?.code ?? "E_IO")
    exit(1)
}
#endif
