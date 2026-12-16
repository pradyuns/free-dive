// swiftc -swift-version 6 macos/Tests/LiveSession.swift -o /tmp/LiveSession
// /tmp/LiveSession --self-test
// /tmp/LiveSession --app "$HOME/Applications/Free Dive Local.app"
// Use an idle desktop with existing AX grants. Any pre-existing TextEdit
// windows are tracked by identity alone. Only a new, exact fixture is used.
// No retries of actions. On uncertain ownership leave the fixture alone.
import AppKit
import ApplicationServices
import Darwin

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
    var bars = [AXUIElement]()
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
            case "AXScrollBar" where read(node, "AXOrientation") as? String == "AXVerticalOrientation": bars.append(node)
            case "AXButton", "AXRadioButton": buttons.append(node)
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

let stopped = "Stopped. No pending approval."
let held = "Held. Try a single, specific request. No action taken."
let hint = "Use one explicit email address or international number starting with +, followed by “saying” and your text."

enum Outcome {
    case preview(String, String, String?, String)
    case negative, cancel, clarify, scroll(Int), recipient

    var events: [[String]] {
        switch self {
        case .preview(_, _, let to, _): [["prepare", to == nil ? "drafted" : "draftReady"]]
        case .negative: [["prepare", "withheld"], ["hold", "withheld"], ["cancel", "stopped"]]
        case .cancel: [["stopped"]]
        case .clarify: [["clarified"]]
        case .recipient: [["prepare", "awaitingRecipient"]]
        case .scroll: [["navigate", "actionStart", "stepVerified", "actionComplete"]]
        }
    }
}

struct Request {
    let text: String
    let outcome: Outcome
    init(_ text: String, _ outcome: Outcome) { self.text = text; self.outcome = outcome }
}

let previews = [
    Request("Create a note saying buy milk", .preview("Notes", "buy milk", nil, "Discard")),
    Request("Create a note saying send the invoice to Sam", .preview("Notes", "send the invoice to Sam", nil, "Stop")),
    Request("Don't create a note saying x", .negative),
    Request("Create a note saying cancel my dentist appointment", .preview("Notes", "cancel my dentist appointment", nil, "Discard")),
    Request("Create a note saying stop by the store", .preview("Notes", "stop by the store", nil, "Discard")),
    Request("Create a note saying hello no cancel", .cancel),
    Request("Email alex@example.com saying can you send the report", .preview("Compose", "can you send the report", "alex@example.com", "Discard")),
    Request("Message +12025550124 saying All set", .preview("Compose", "All set", "+12025550124", "Stop")),
    Request("No, email alex@example.com saying hello", .clarify),
    Request("Email Alice and Bob saying hi", .clarify),
    Request("Email Alice saying hi", .recipient),
    Request("Make a new document that says Meet me here", .preview("TextEdit", "Meet me here", nil, "Discard")),
    Request("Message +12025550124 saying call me tomorrow", .preview("Compose", "call me tomorrow", "+12025550124", "Discard")),
    Request("Email alex@example.com saying call me wait cancel that", .cancel),
    Request("Create a document saying Weekend plans", .preview("TextEdit", "Weekend plans", nil, "Stop")),
    Request("Create a note saying call me tomorrow", .preview("Notes", "call me tomorrow", nil, "Discard"))
]
let navigation = [
    Request("Scroll down", .scroll(1)), Request("Don't scroll up", .negative),
    Request("cancel that", .cancel), Request("Scroll down", .scroll(1)),
    Request("Stop!", .cancel), Request("Scroll up", .scroll(-1)),
    Request("Don't scroll down", .negative), Request("Scroll down", .scroll(1))
]
let afterManual = Request("Scroll up", .scroll(-1))

// Match an exact trace prefix, not just totals. A repeated status label cannot
// satisfy a new turn, and any extra event (including a reconnect) fails closed.
struct Row: Decodable {
    let v, seq, simulatedSends: Int
    let target, event: String
}
struct Event: Equatable {
    let name, target: String
    init(_ name: String, _ target: String) { self.name = name; self.target = target }
}

func decode(_ data: Data) throws -> [Event] {
    var events = [Event]()
    for line in data.split(separator: 10) {
        let row = try JSONDecoder().decode(Row.self, from: line)
        guard row.v == 3, row.seq == events.count, row.simulatedSends == 0 else { throw Failure("E_LOG_ROW") }
        events.append(Event(row.event, row.target))
    }
    return events
}

func match(_ actual: [Event], _ choices: [[Event]]) throws -> Bool {
    guard choices.contains(where: { $0.starts(with: actual) }) else { throw Failure("E_UNEXPECTED_EVENT") }
    return choices.contains(actual)
}

// Identify the exclusive writer by its live descriptor, without listing the
// log directory or opening anyone else's test runs.
func sessionLog(_ process: Process) throws -> (URL, FileHandle) {
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/FreeDive/PilotTests").resolvingSymlinksInPath()
    let pid = process.processIdentifier
    var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
    let bytes = entries.withUnsafeMutableBytes {
        proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
    }
    guard bytes > 0 else { throw Failure("E_PID_FDS") }
    for entry in entries.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride) where entry.proc_fdtype == PROX_FDTYPE_VNODE {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
        let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().path == dir.path, url.pathExtension == "jsonl",
              UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { continue }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("E_LOG_OPEN") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let identity = info.pvip.vip_vi.vi_stat
        var s = stat()
        guard process.isRunning, fstat(fd, &s) == 0, s.st_ino == identity.vst_ino,
              UInt32(bitPattern: s.st_dev) == identity.vst_dev, s.st_uid == getuid(),
              s.st_nlink == 1, s.st_mode == S_IFREG | 0o600 else { throw Failure("E_LOG_IDENTITY") }
        return (url, file)
    }
    throw Failure("E_NO_OWN_LOG")
}

func verifyIdentity(_ url: URL, _ file: FileHandle) throws {
    var a = stat(), b = stat()
    guard fstat(file.fileDescriptor, &a) == 0, lstat(url.path, &b) == 0,
          a.st_dev == b.st_dev, a.st_ino == b.st_ino, b.st_nlink == 1
    else { throw Failure("E_REPLACED_FILE") }
}

func removeOwned(_ url: URL, _ file: FileHandle) throws {
    try verifyIdentity(url, file)
    guard unlink(url.path) == 0 else { throw Failure("E_CLEANUP") }
}
func height(_ element: AXUIElement) -> Double? {
  var size = CGSize.zero
  guard let raw = read(element, "AXSize"), CFGetTypeID(raw) == AXValueGetTypeID(),
        AXValueGetValue(raw as! AXValue, .cgSize, &size), size.height.isFinite,
        size.height > 0 else { return nil }
  return size.height
}

struct Position {
    let value, viewport, range: Double
    func verify(_ next: Position, direction: Int = 0) throws {
        let distance = (next.value - value) * range
        guard viewport == next.viewport, range == next.range,
              abs(distance - Double(direction) * viewport * 0.8) <= (direction == 0 ? 0.01 : viewport * 0.03)
        else { throw Failure("E_MOVEMENT") }
    }
}

func exactDocument(_ raw: String, _ url: URL) -> Bool {
    guard let doc = URL(string: raw), doc.isFileURL, doc.query == nil, doc.fragment == nil,
          doc.host == nil || doc.host == "" || doc.host == "localhost" else { return false }
    return doc.standardizedFileURL.path == url.path
}

let editorID = "com.apple.TextEdit"
struct Fixture {
    let editor: NSRunningApplication
    let window: AXUIElement
    let previous: Set<AXUIElement>
    let url: URL
    let file: FileHandle
    let content: String

    func check() throws {
        try verifyIdentity(url, file)
        let root = AXUIElementCreateApplication(editor.processIdentifier)
        guard NSRunningApplication.runningApplications(withBundleIdentifier: editorID) == [editor],
              !previous.contains(window), try Set(windows(editor)) == previous.union([window]),
              try element(root, "AXMainWindow") == window,
              read(window, "AXSubrole") as? String == "AXStandardWindow",
              let path = read(window, "AXDocument") as? String, exactDocument(path, url)
        else { throw Failure("E_FIXTURE_CHANGED") }
        try owned(window, by: editor)
    }

    func measure() throws -> (AXUIElement, Position) {
        try check()
        let ui = try Controls(window, editor, editor: true)
        guard ui.bars.count == 1, let bar = ui.bars.first, ui.fields.count == 1,
              let full = height(ui.fields[0]), let viewport = height(try element(bar, "AXParent")),
              full > viewport * 4, let value = read(bar, "AXValue") as? Double, (0...1).contains(value)
        else { throw Failure("E_GEOMETRY") }
        try check()
        return (bar, Position(value: value, viewport: viewport, range: full - viewport))
    }

    func clean() throws {
        try check()
        let ui = try Controls(window, editor, editor: true)
        let close = try element(window, "AXCloseButton")
        try owned(close, by: editor)
        let edited = [window, close].compactMap { read($0, "AXEdited") as? Bool }
        try file.seek(toOffset: 0)
        guard edited.contains(false), !edited.contains(true),
              read(close, "AXSubrole") as? String == "AXCloseButton",
              try element(close, "AXWindow") == window,
              ui.fields.count == 1, let field = ui.fields.first,
              read(field, "AXNumberOfCharacters") as? Int == content.utf16.count,
              let value = read(field, "AXValue") as? String, value.utf8.elementsEqual(content.utf8),
              try file.read(upToCount: content.utf8.count + 1) == Data(content.utf8)
        else { throw Failure("E_EDITED") }
        try check()
        guard AXUIElementPerformAction(close, "AXPress" as CFString) == .success else { throw Failure("E_CLOSE") }
        // Closing a document can briefly make the application busy. Only
        // repeat reads, never the close. Require the prior window set back.
        _ = try wait(4, "E_STILL_OPEN") {
            guard let remaining = try? windows(editor) else { return nil as Bool? }
            return Set(remaining) == previous ? true : nil
        }
        try removeOwned(url, file)
    }
}

func openFixture() throws -> Fixture {
    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: editorID)
    guard existing.count <= 1 else { throw Failure("E_EDITORS") }
    let previous = try Set(existing.first.map(windows) ?? [])
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("FreeDive-\(UUID().uuidString).txt")
    let content = String(repeating: "Free Dive scroll test\n", count: 500)
    let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure("E_TEMP") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let opener = Process()
    opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    opener.arguments = ["-b", editorID, url.path]
    opener.standardError = FileHandle.nullDevice
    do {
        try file.write(contentsOf: Data(content.utf8))
        try opener.run()
    } catch {
        try removeOwned(url, file)
        throw Failure("E_OPEN")
    }
    defer { if opener.isRunning { opener.terminate() } }
    return try wait(10, "E_NO_ISOLATED_FIXTURE") {
        guard !opener.isRunning, opener.terminationStatus == 0,
              let editor = NSRunningApplication.runningApplications(withBundleIdentifier: editorID).first,
              existing.isEmpty || existing.first == editor,
              let list = try? windows(editor), list.count == previous.count + 1,
              let added = list.first(where: { !previous.contains($0) }) else { return nil }
        let fixture = Fixture(editor: editor, window: added, previous: previous, url: url, file: file, content: content)
        guard (try? fixture.check()) != nil else { return nil }
        return fixture
    }
}

extension Controls {
    func clearReview() throws -> Bool {
        for name in ["Discard", "Review draft", "Create note", "Create document", "Open email draft", "Open message draft",
                     "Insert into empty TextEdit document", "Run these steps", "Cancel"] {
            if try button(name) != nil { return false }
        }
        return true
    }
}

@MainActor
func exercise(_ fixture: Fixture, _ process: Process, _ app: NSRunningApplication,
              _ window: AXUIElement, _ log: FileHandle) throws -> [Event] {
    var history = [Event]()
    var target = "Home"
    var connected = false
    var times = [Double]()
    var last = try fixture.measure().1
    guard last.value == 0 else { throw Failure("E_INITIAL_POSITION") }

    func ui() throws -> Controls {
        guard process.isRunning, app.isActive, try windows(app) == [window] else { throw Failure("E_SESSION") }
        let ui = try Controls(window, app)
        if connected, try ui.button("Disconnect") == nil { throw Failure("E_DISCONNECTED") }
        return ui
    }

    func expect(_ tails: [[Event]]) throws {
        let choices = tails.map { history + $0 }
        history = try wait(8, "E_TRACE_TIMEOUT") {
            let actual = try readTrace(log)
            return try match(actual, choices) ? actual : nil
        }
    }

    @discardableResult
    func press(_ name: String) throws -> ContinuousClock.Instant {
        guard ["Run", "Stop", "Discard", "Review draft", "TextEdit", "Connect existing window"].contains(name),
              let node = try ui().button(name), read(node, "AXEnabled") as? Bool == true
        else { throw Failure("E_CONTROL_" + name) }
        try owned(node, by: app)
        try last.verify(fixture.measure().1)
        let start = ContinuousClock.now
        guard process.isRunning, app.isActive, AXUIElementPerformAction(node, "AXPress" as CFString) == .success
        else { throw Failure("E_PRESS_" + name) }
        return start
    }

    try expect([[Event("opened", target)]])
    _ = try wait(5, "E_COMMAND_READY") { () -> Bool? in
        let controls = try ui()
        guard controls.fields.count == 1, let field = controls.fields.first,
              read(field, "AXEnabled") as? Bool == true else { return nil }
        return true
    }
    // Pin the command field before Connect adds the optional watch field.
    var commandField: AXUIElement?
    func command(_ controls: Controls) throws -> AXUIElement {
        let matches = controls.fields.filter { read($0, "AXIdentifier") as? String == "command" }
        if matches.count == 1 { return matches[0] }
        if !connected, controls.fields.count == 1, let field = controls.fields.first { return field }
        if connected, let field = commandField, controls.fields.contains(field) { return field }
        throw Failure("E_COMMAND_FIELD")
    }
    func enter(_ value: String, into original: AXUIElement, enabling button: String) throws {
        try owned(original, by: app)
        // Connecting briefly disables the SwiftUI field. Reacquire its field
        // editor before setting AXValue, just as a user would click to type.
        if read(original, "AXFocused") as? Bool != true {
            guard AXUIElementSetAttributeValue(original, "AXFocused" as CFString, kCFBooleanTrue) == .success
            else { throw Failure("E_COMMAND_FOCUS") }
            _ = try wait(2, "E_NOT_FOCUSED") {
                read(original, "AXFocused") as? Bool == true ? true : nil
            }
        }
        guard read(original, "AXValue") as? String == "", read(original, "AXEnabled") as? Bool == true,
              AXUIElementSetAttributeValue(original, "AXValue" as CFString, value as CFString) == .success
        else { throw Failure("E_FIELD") }
        _ = try wait(3, "E_BINDING") { () -> Bool? in
            let current = try ui()
            guard let run = try current.button(button), read(run, "AXEnabled") as? Bool == true,
                  read(original, "AXValue") as? String == value else { return nil }
            return true
        }
    }
    func submit(_ request: Request, correcting: Bool = false) throws {
        print("Request", times.count + 1)
        let before = try ui()
        guard try before.clearReview() != correcting else { throw Failure("E_PRIOR_REVIEW") }
        let original = try command(before)
        try enter(request.text, into: original, enabling: "Run")
        if correcting {
            try expect([[Event("editing", target), Event("reviewInvalidated", target)]])
            guard try ui().clearReview() else { throw Failure("E_STALE_APPROVAL") }
        }
        var prefix = [Event("typed", target)]
        if correcting { prefix.append(Event("editedDraft", target)) }
        if case let .preview(destination, _, _, _) = request.outcome, destination != target {
            target = destination
            prefix.append(Event("routed", target))
        }
        let start = try press("Run")
        try expect(request.outcome.events.map { prefix + $0.map { Event($0, target) } })
        var direction = 0
        if case .scroll(let sign) = request.outcome { direction = sign }
        _ = try wait(4, "E_RESULT") { () -> Bool? in
            let current = try ui()
            guard current.shows(request.text), read(try command(current), "AXValue") as? String == "" else { return nil }
            let status: String
            switch request.outcome {
            case let .preview(destination, body, to, _):
                let approval = to == nil ? (destination == "Notes" ? "Create note" : "Create document")
                    : (to == "alex@example.com" ? "Open email draft" : "Open message draft")
                guard try current.button(approval) != nil, try current.button("Discard") != nil,
                      current.shows(body), to.map({ current.shows("To  " + $0) }) ?? true else { return nil }
                return true
            case .scroll: status = "Verified 1 of 1 steps."
            case .recipient:
                guard current.shows("Who is Alice?"), current.shows("hi"),
                      try current.button("Review draft") != nil, try current.button("Open email draft") == nil
                else { return nil }
                return true
            case .clarify: status = hint
            case .cancel: status = stopped
            case .negative: status = history.last?.name == "stopped" ? stopped : held
            }
            return try current.shows(status) && current.clearReview() ? true : nil
        }
        let position = try fixture.measure().1
        try last.verify(position, direction: direction)
        last = position
        let elapsed = start.duration(to: .now).components
        let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        times.append(ms)
        print("Verified", times.count, "ms", Int(ms), "scroll", last.value)
        if case .recipient = request.outcome {
            let fields = try ui().fields.filter { $0 != original }
            guard fields.count == 1 else { throw Failure("E_ADDRESS_FIELD") }
            try enter("alex@example.com", into: fields[0], enabling: "Review draft")
            try press("Review draft")
            try expect([[Event("recipientResolved", target), Event("draftReady", target)]])
            _ = try wait(3, "E_ADDRESS_RESULT") { () -> Bool? in
                let current = try ui()
                guard current.shows("To  alex@example.com"), current.shows("hi"),
                      try current.button("Open email draft") != nil, try current.button("Review draft") == nil
                else { return nil }
                return true
            }
            try submit(Request("Change it to buy milk", .preview("Compose", "buy milk", "alex@example.com", "Discard")), correcting: true)
        }
        if case .preview(_, let body, _, let dismiss) = request.outcome {
            try press(dismiss)
            try expect([[Event("stopped", target)]])
            _ = try wait(3, "E_DISMISS") { () -> Bool? in
                let current = try ui()
                return try current.shows(stopped) && !current.shows(body) && current.clearReview() ? true : nil
            }
        }
        try last.verify(fixture.measure().1)
    }

    for request in previews { try submit(request) }
    try press("TextEdit")
    target = "TextEdit"
    try expect([[Event("detached", target)]])
    _ = try wait(3, "E_SELECT") { try ui().button("Connect existing window") }
    commandField = try command(ui())
    try press("Connect existing window")
    try expect([[Event("detached", target), Event("attached", target)]])
    _ = try wait(4, "E_CONNECT") { try ui().button("Disconnect") }
    connected = true
    for request in navigation { try submit(request) }
    let (bar, before) = try fixture.measure()
    try last.verify(before)
    guard AXUIElementSetAttributeValue(bar, "AXValue" as CFString, NSNumber(value: 0.42)) == .success
    else { throw Failure("E_MANUAL") }
    last = try fixture.measure().1
    guard abs(last.value - 0.42) < 0.01, abs(last.value - before.value) > 0.05 else { throw Failure("E_MANUAL_VALUE") }
    try submit(afterManual)
    try expect([[]])
    let later = times.dropFirst()
    let counts = Dictionary(grouping: history, by: \.name).mapValues(\.count)
    guard times.count >= 20, counts["typed"] == times.count, counts["attached"] == 1,
          counts["recipientResolved"] == 1, counts["reviewInvalidated"] == 1, counts["editedDraft"] == 1,
          let first = times.first, let worst = later.max() else { throw Failure("E_COUNT") }
    print("requests", times.count, "creation_previews", counts["drafted", default: 0],
          "composer_previews", counts["draftReady", default: 0], "scrolls", counts["actionComplete", default: 0],
          "first_ms", Int(first), "later_mean_ms", Int(later.reduce(0, +) / Double(later.count)), "later_max_ms", Int(worst))
    return history
}

func readTrace(_ log: FileHandle) throws -> [Event] {
    try log.seek(toOffset: 0)
    guard let data = try log.read(upToCount: 131072), data.count < 131072, data.last == 10
    else { throw Failure("E_LOG_DATA") }
    return try decode(data)
}

@MainActor
func run(_ bundle: URL) throws {
    guard AXIsProcessTrusted(), AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5) == .success
    else { throw Failure("E_AX_GRANT") }
    let executable = bundle.appendingPathComponent("Contents/MacOS/FreeDiveLocal")
    guard Bundle(url: bundle)?.executableURL?.standardizedFileURL.path == executable.standardizedFileURL.path,
          FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure("E_BUNDLE") }
    let fixture = try openFixture()
    var cleanupAttempted = false
    defer {
        if !cleanupAttempted {
            do { try fixture.clean() } catch { print("Fixture retained or cleanup unverified") }
        }
    }
    let process = Process()
    process.executableURL = executable
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.environment = ["FD_PILOT_UI_TEST": "1", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                           "TMPDIR": FileManager.default.temporaryDirectory.path]
    try process.run()
    var output: (URL, FileHandle)?
    func finish() throws {
        if process.isRunning { process.terminate() }
        _ = try wait(5, "E_EXIT") { process.isRunning ? nil : true }
        if let (url, file) = output {
            try verifyIdentity(url, file)
            output = nil
        }
    }
    defer {
        if process.isRunning || output != nil {
            do { try finish() } catch { print("Child or log cleanup unverified") }
        }
    }
    let app = try wait(10, "E_LAUNCH") { () -> NSRunningApplication? in
        guard process.isRunning else { throw Failure("E_EXITED") }
        guard let app = NSRunningApplication(processIdentifier: process.processIdentifier),
              app.isFinishedLaunching else { return nil }
        return app
    }
    let (url, log) = try sessionLog(process)
    output = (url, log)
    let window = try wait(5, "E_PILOT_WINDOW") { () -> AXUIElement? in
        guard app.isActive, let list = try? windows(app), list.count == 1, read(list[0], "AXTitle") as? String == "Free Dive"
        else { return nil }
        return list[0]
    }
    let history = try exercise(fixture, process, app, window, log)
    guard process.isRunning else { throw Failure("E_RESTART") }
    try finish()
    guard try readTrace(log) == history else { throw Failure("E_LATE_EVENT") }
    cleanupAttempted = true
    try fixture.clean()
    print("PASS one PID, one connection, zero unexpected actions")
}

@MainActor
func selfTest() throws {
    func reject(_ test: () throws -> Void) throws {
        do { try test() } catch { return }
        throw Failure("E_FALSE_PASS")
    }
    let opened = Event("opened", "Home")
    let row = #"{"v":3,"seq":0,"simulatedSends":0,"event":"opened","target":"Home"}"#
    guard try decode(Data(row.utf8)) == [opened], previews.count + navigation.count + 1 >= 20,
          try match([opened], [[opened]]), try !match([], [[opened]]) else { throw Failure("E_SELF") }
    try reject { _ = try decode(Data((row + "\n" + row).utf8)) }
    try reject { _ = try decode(Data(row.replacingOccurrences(of: "Sends\":0", with: "Sends\":1").utf8)) }
    for forbidden in ["createRequested", "composerRequested", "simulated", "attached", "actionStart", "focusLost"] {
        try reject { _ = try match([opened, Event(forbidden, "TextEdit")], [[opened]]) }
    }
    let url = URL(fileURLWithPath: "/private/tmp/unique.txt")
    guard exactDocument(url.absoluteString, url), !exactDocument(url.absoluteString + ".bak", url),
          !exactDocument("https://example.com/private/tmp/unique.txt", url) else { throw Failure("E_URL") }
    func point(_ value: Double) -> Position { Position(value: value, viewport: 500, range: 10000) }
    try point(0.42).verify(point(0.38), direction: -1)
    try point(0).verify(point(0.04), direction: 1)
    try point(0.42).verify(point(0.42))
    try reject { try point(0.42).verify(point(0.41)) }
    try reject { try point(0.42).verify(point(0.42), direction: 1) }
    try reject { try point(0.42).verify(point(0.46), direction: -1) }
    print("PASS offline session checks")
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--self-test"] { try selfTest() }
    else if args.count == 2, args[0] == "--app" { try run(URL(fileURLWithPath: args[1])) }
    else { throw Failure("Usage: LiveSession --app PATH | --self-test") }
} catch {
    print("FAIL", (error as? Failure)?.code ?? "E_SYSTEM")
    exit(1)
}
