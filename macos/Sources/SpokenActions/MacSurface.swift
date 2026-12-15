import AppKit
import ApplicationServices

enum PilotTarget: String, CaseIterable, Sendable {
    case sample = "Sample", notes = "Notes", textEdit = "TextEdit", safari = "Safari"
    var bundle: String {
        switch self {
        case .textEdit: "com.apple.TextEdit"
        case .safari: "com.apple.Safari"
        case .sample: ""
        case .notes: "com.apple.Notes"
        }
    }
}

/// All AX reads and writes are serial, limited to an explicitly attached
/// native window. Never synthesize clicks, keys, or fall back to focus.
actor MacSurface: DesktopSurface {
    let pid: pid_t
    let kind: PilotTarget
    private let app: AXUIElement
    private var window: AXUIElement?
    private var identities: [AXUIElement] = []
    private var deadline = ContinuousClock.now

    init(pid: pid_t, kind: PilotTarget) {
        self.kind = kind
        self.pid = pid
        self.app = AXUIElementCreateApplication(pid)
    }

    private func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success else { return nil }
        return result
    }

    private func unsaved(_ root: AXUIElement) -> Bool {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(root, "AXDocument" as CFString, &value) == .noValue
    }

    private func child(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let raw = read(node, key), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private func owned(_ node: AXUIElement) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(node, &owner) == .success && owner == pid
    }

    private func root() throws -> AXUIElement {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw DesktopError.permission }
        guard kind != .sample, kind != .notes, pid > 0, pid != getpid(),
              let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
              running.bundleIdentifier == kind.bundle, !running.isHidden,
              let root = child(app, "AXMainWindow"), owned(root),
              read(root, "AXSubrole") as? String == "AXStandardWindow",
              read(root, "AXMinimized") as? Bool == false,
              (read(root, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { throw DesktopError.window }
        if let window, !CFEqual(window, root) { throw DesktopError.changed }
        return root
    }

    func connect() throws -> DesktopState {
        guard AXIsProcessTrusted() else { throw DesktopError.permission }
        guard AXUIElementSetMessagingTimeout(app, 0.08) == .success else { throw DesktopError.unavailable }
        deadline = .now + .milliseconds(300)
        window = try root()
        return try inspect()
    }

    // Window-server IDs are used only for opt-in observation, never to dispatch.
    func visualID() throws -> CGWindowID {
        deadline = .now + .milliseconds(250)
        let root = try root()
        var point = CGPoint.zero, size = CGSize.zero
        guard let p = read(root, "AXPosition"), let s = read(root, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                  as? [[String: Any]] else { throw DesktopError.window }
        let ids = rows.compactMap { row -> CGWindowID? in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: bounds) == CGRect(origin: point, size: size)
            else { return nil }
            return row[kCGWindowNumber as String] as? CGWindowID
        }
        guard ids.count == 1 else { throw DesktopError.window }
        return ids[0]
    }

    private func id(_ node: AXUIElement) throws -> Int {
        guard owned(node), let root = window, let parent = child(node, "AXWindow"),
              CFEqual(root, parent) else { throw DesktopError.changed }
        if let index = identities.firstIndex(where: { CFEqual($0, node) }) { return index }
        guard identities.count < 256 else { throw DesktopError.changed }
        identities.append(node)
        return identities.count - 1
    }

    private func scan() throws -> DesktopState {
        let root = try root()
        guard window != nil else { throw DesktopError.window }
        var pending = [root], visited = 0
        var bars = [AXUIElement](), fields = [AXUIElement](), groups = [[AXUIElement]]()
        while let node = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            guard visited <= 180, ContinuousClock.now < deadline, owned(node),
                  let role = read(node, "AXRole") as? String else { throw DesktopError.unavailable }
            switch role {
            case "AXSheet", "AXDialog": throw DesktopError.window
            case "AXWebArea", "AXToolbar", "AXMenu", "AXTextField", "AXButton", "AXStaticText": continue
            case "AXTextArea":
                if kind == .textEdit { fields.append(node) }
                continue
            case "AXTabGroup":
                if let tabs = read(node, "AXTabs") as? [AXUIElement], !tabs.isEmpty { groups.append(tabs) }
            case "AXScrollBar":
                if read(node, "AXOrientation") as? String == "AXVerticalOrientation" { bars.append(node) }
                continue
            default: break
            }
            if let children = read(node, "AXChildren") as? [AXUIElement] {
                guard children.count + pending.count + visited <= 180 else { throw DesktopError.unavailable }
                pending.append(contentsOf: children)
            }
        }
        var tabs = [Int](), selected: Int?, bar: Int?, position: Double?, editor: Int?
        if groups.count == 1, let group = groups.first, group.count <= 64 {
            var active = [Int]()
            var candidates = [Int]()
            for (i, tab) in group.enumerated() {
                guard read(tab, "AXRole") as? String == "AXRadioButton",
                      let value = read(tab, "AXValue") as? Int, (0...1).contains(value) else { break }
                if value == 1 { active.append(i) }
                candidates.append(try id(tab))
            }
            if active.count == 1, candidates.count == group.count {
                tabs = candidates
                selected = active[0]
            }
        }
        if bars.count == 1, let node = bars.first, let n = read(node, "AXValue") as? NSNumber {
            bar = try id(node)
            position = n.doubleValue
        }
        if kind == .textEdit, fields.count == 1, let node = fields.first,
           read(node, "AXNumberOfCharacters") as? Int == 0, read(node, "AXValue") as? String == "",
           unsaved(root), read(node, "AXEnabled") as? Bool == true {
            editor = try id(node)
        }
        var fingerprint = Hasher()
        let title = read(root, "AXTitle") as? String ?? ""
        fingerprint.combine(title)
        fingerprint.combine(read(root, "AXDocument") as? String)
        _ = try self.root()
        return DesktopState(title: title, document: fingerprint.finalize(), tabs: tabs, selection: selected,
                            scrollbar: bar, position: position, emptyEditor: editor)
    }

    func inspect() throws -> DesktopState {
        deadline = .now + .milliseconds(350)
        return try scan()
    }

    private func set(_ node: AXUIElement, _ attribute: String, _ value: CFTypeRef) throws {
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(node, attribute as CFString, &writable) == .success,
              writable.boolValue else { throw DesktopError.unavailable }
        try Task.checkCancellation()
        guard AXUIElementSetAttributeValue(node, attribute as CFString, value) == .success
        else { throw DesktopError.unverified }
    }

    func perform(_ step: DesktopStep, before: DesktopState, target: Double) throws {
        guard try inspect() == before, try before.destination(step) == target else { throw DesktopError.changed }
        if step.tab {
            let button = identities[before.tabs[Int(target)]]
            guard read(button, "AXEnabled") as? Bool == true else { throw DesktopError.unavailable }
            try Task.checkCancellation()
            guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            else { throw DesktopError.unverified }
        } else if let bar = before.scrollbar {
            try set(identities[bar], "AXValue", NSNumber(value: target))
        } else { throw DesktopError.unavailable }
    }

    func write(_ text: String, before: DesktopState) throws {
        guard kind == .textEdit, !text.isEmpty, let field = before.emptyEditor,
              try inspect() == before else { throw DesktopError.notEmpty }
        let editor = identities[field]
        // Never replace the whole document. Insert only at an empty selection.
        var range = CFRange()
        guard let raw = read(editor, "AXSelectedTextRange"), CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location == 0, range.length == 0,
              read(editor, "AXNumberOfCharacters") as? Int == 0 else { throw DesktopError.notEmpty }
        try set(editor, "AXSelectedText", text as CFString)
        deadline = .now + .milliseconds(150)
        guard (try? root()) != nil, read(editor, "AXValue") as? String == text else { throw DesktopError.unverified }
    }
}
