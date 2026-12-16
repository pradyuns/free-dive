import AppKit
import ApplicationServices

enum PilotTarget: String, CaseIterable, Sendable {
    case home = "Home", notes = "Notes", textEdit = "TextEdit", safari = "Safari", compose = "Compose", sample = "Sample"

    var hasWindow: Bool { self == .safari || self == .textEdit }
    var bundle: String {
        switch self {
        case .textEdit: "com.apple.TextEdit"
        case .safari: "com.apple.Safari"
        case .sample, .home, .compose: ""
        case .notes: "com.apple.Notes"
        }
    }
}

/// All AX reads and writes are serial, limited to an explicitly attached
/// native window. Never synthesize clicks, keys, or fall back to focus.
actor MacSurface: DesktopSurface {
    let pid: pid_t
    let kind: PilotTarget
    #if FD_LIVE_FIXTURES
    private var fixtureFile: URL?
    func restrict(to file: URL) { fixtureFile = file.resolvingSymlinksInPath() }
    #endif
    private let app: AXUIElement
    private let windowIdentity = UUID()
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

    // Only explicit absence can describe a leaf. A timeout or malformed array
    // could hide a second candidate anywhere below this node.
    static func elements(_ status: AXError, _ raw: CFTypeRef?, required: Bool = false) throws -> [AXUIElement] {
        if !required && (status == .attributeUnsupported || status == .noValue) { return [] }
        guard status == .success, let values = raw as? [AnyObject],
              values.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }),
              let nodes = values as? [AXUIElement] else { throw DesktopError.unavailable }
        return nodes
    }

    private func elements(_ node: AXUIElement, _ key: String, required: Bool = false) throws -> [AXUIElement] {
        try checkDeadline()
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(node, key as CFString, &raw)
        return try Self.elements(status, raw, required: required)
    }

    private func checkDeadline() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw DesktopError.unavailable }
    }

    private struct Document: Equatable {
        let title: String
        let location: String?
        let unsaved: Bool

        var fingerprint: Int {
            var hash = Hasher()
            hash.combine(title)
            hash.combine(location)
            hash.combine(unsaved)
            return hash.finalize()
        }
    }

    private func document(_ root: AXUIElement) throws -> Document {
        guard let title = read(root, "AXTitle") as? String, !title.isEmpty else { throw DesktopError.changed }
        var raw: CFTypeRef?
        try checkDeadline()
        let status = AXUIElementCopyAttributeValue(root, "AXDocument" as CFString, &raw)
        switch status {
        case .success:
            guard let location = raw as? String else { throw DesktopError.changed }
            return Document(title: title, location: location, unsaved: false)
        case .noValue, .attributeUnsupported:
            return Document(title: title, location: nil, unsaved: status == .noValue)
        default: throw DesktopError.changed
        }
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
        guard kind.hasWindow, pid > 0, pid != getpid(),
              let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
              running.bundleIdentifier == kind.bundle, !running.isHidden,
              let root = child(app, "AXMainWindow"), owned(root),
              read(root, "AXSubrole") as? String == "AXStandardWindow",
              read(root, "AXMinimized") as? Bool == false,
              try elements(root, "AXSheets").isEmpty else { throw DesktopError.window }
        #if FD_LIVE_FIXTURES
        if let fixtureFile {
            guard kind == .textEdit, let path = read(root, "AXDocument") as? String,
                  let file = URL(string: path), file.isFileURL,
                  file.resolvingSymlinksInPath() == fixtureFile else { throw DesktopError.changed }
        }
        #endif
        if let window, !CFEqual(window, root) { throw DesktopError.changed }
        return root
    }

    func pin() throws {
        guard window == nil else { throw DesktopError.changed }
        guard AXIsProcessTrusted() else { throw DesktopError.permission }
        guard AXUIElementSetMessagingTimeout(app, 0.08) == .success else { throw DesktopError.unavailable }
        deadline = .now + .milliseconds(300)
        window = try root()
    }

    func connect() throws -> DesktopState {
        try pin()
        return try inspect()
    }

    // Window-server IDs are used only for opt-in observation, never to dispatch.
    func visualID() throws -> CGWindowID {
        deadline = .now + .milliseconds(250)
        let root = try root()
        guard window != nil else { throw DesktopError.window }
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
        guard ids.count == 1, ids[0] != kCGNullWindowID else { throw DesktopError.window }
        _ = try self.root()
        try checkDeadline()
        return ids[0]
    }

    static func matchesVisualScope(_ baseline: DesktopState, windowID: CGWindowID,
                                   fresh: DesktopState, currentID: CGWindowID?) -> Bool {
        windowID != kCGNullWindowID && currentID == windowID &&
            baseline.windowIdentity != nil && fresh.sameScope(as: baseline)
    }

    func matchesVisualScope(_ baseline: DesktopState, windowID: CGWindowID) -> Bool {
        guard kind == .textEdit, let fresh = try? inspect(),
              Self.matchesVisualScope(baseline, windowID: windowID, fresh: fresh, currentID: try? visualID()),
              let final = try? document(root()), final.title == baseline.title,
              final.fingerprint == baseline.document else { return false }
        return !Task.isCancelled && ContinuousClock.now < deadline
    }

    private func id(_ node: AXUIElement) throws -> Int {
        guard owned(node), let root = window, let parent = child(node, "AXWindow"),
              CFEqual(root, parent) else { throw DesktopError.changed }
        if let index = identities.firstIndex(where: { CFEqual($0, node) }) { return index }
        guard identities.count < 256 else { throw DesktopError.changed }
        identities.append(node)
        return identities.count - 1
    }

    // Safari 26 exposes its tab strip as a direct child of the window,
    // separate from the AXTabGroup that hosts the page. Page-provided
    // radio buttons and toolbars are never eligible for a tab switch.
    private func safariStrip(_ node: AXUIElement, root: AXUIElement) throws -> [AXUIElement] {
        guard let parent = child(node, "AXParent"), CFEqual(parent, root),
              read(node, "AXSubrole") as? String == "AXOpaqueProviderList" else { return [] }
        let entries = try elements(node, "AXChildren", required: true)
        guard !entries.isEmpty, entries.count <= 64 else { throw DesktopError.unavailable }
        for entry in entries {
            guard read(entry, "AXRole") as? String == "AXRadioButton",
                  read(entry, "AXSubrole") as? String == "AXTabButton",
                  let strip = child(entry, "AXParent"), CFEqual(strip, node)
            else { throw DesktopError.unavailable }
        }
        return entries
    }

    private func canPress(_ button: AXUIElement) -> Bool {
        var enabled: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(button, "AXEnabled" as CFString, &enabled)
        if status == .success { return enabled as? Bool == true }
        guard status == .attributeUnsupported, kind == .safari,
              read(button, "AXSubrole") as? String == "AXTabButton" else { return false }
        var actions: CFArray?
        return AXUIElementCopyActionNames(button, &actions) == .success &&
            (actions as? [String])?.contains("AXPress") == true
    }

    // Safari can host one layout group in the web process between its tab
    // container and the native page scroll area. Never treat that foreign
    // element as a control or descend into arbitrary web content.
    static func allowsPageBridge(_ kind: PilotTarget, path: [String], role: String,
                                 children: [String], sameApp: Bool, sameWindow: Bool) -> Bool {
        kind == .safari && path == ["AXWindow", "AXSplitGroup", "AXTabGroup", "AXGroup"] &&
            role == "AXGroup" && children == ["AXScrollArea"] && sameApp && sameWindow
    }

    private func pageBridge(_ node: AXUIElement, root: AXUIElement, path: [String], role: String) throws -> AXUIElement {
        var owner: pid_t = 0
        guard kind == .safari, role == "AXGroup",
              AXUIElementGetPid(node, &owner) == .success, owner > 0, owner != getpid() else {
            throw DesktopError.unavailable
        }
        let children = try elements(node, "AXChildren", required: true)
        guard children.count == 1, let page = children.first,
              let pageRole = read(page, "AXRole") as? String, let window = child(page, "AXWindow"),
              Self.allowsPageBridge(kind, path: path, role: role, children: [pageRole],
                                    sameApp: owned(page), sameWindow: CFEqual(window, root))
        else { throw DesktopError.unavailable }
        let contents = try elements(page, "AXChildren", required: true)
        guard !contents.isEmpty, contents.count <= 4 else { throw DesktopError.unavailable }
        var webAreas = 0
        for item in contents {
            guard owned(item), let itemRole = read(item, "AXRole") as? String,
                  itemRole == "AXWebArea" || itemRole == "AXScrollBar" else { throw DesktopError.unavailable }
            if itemRole == "AXWebArea" { webAreas += 1 }
        }
        guard webAreas == 1 else { throw DesktopError.unavailable }
        return page
    }

    // Numeric AX geometry only. Never enter the web area or read its text.
    private func pageStep(for bar: AXUIElement) -> Double? {
        guard let area = child(bar, "AXParent"), owned(area),
              read(area, "AXRole") as? String == "AXScrollArea",
              let items = try? elements(area, "AXChildren", required: true) else { return nil }
        let expected = kind == .safari ? "AXWebArea" : "AXTextArea"
        let contents = items.filter { owned($0) && read($0, "AXRole") as? String == expected }
        func height(_ item: AXUIElement) -> Double? {
            var size = CGSize.zero
            guard let raw = read(item, "AXSize"), CFGetTypeID(raw) == AXValueGetTypeID(),
                  AXValueGetValue(raw as! AXValue, .cgSize, &size) else { return nil }
            return size.height
        }
        guard contents.count == 1, let content = contents.first,
              let parent = child(content, "AXParent"), CFEqual(parent, area),
              let visible = height(area), let full = height(content) else { return nil }
        return DesktopState.pageStep(viewport: visible, content: full)
    }

    private func scan() throws -> DesktopState {
        let root = try root()
        guard window != nil else { throw DesktopError.window }
        let initial = try document(root)
        var pending: [(AXUIElement, [String])] = [(root, [])], visited = 0
        var bars = [AXUIElement](), fields = [AXUIElement](), groups = [[AXUIElement]]()
        while let (node, path) = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            guard visited <= 180, ContinuousClock.now < deadline else { throw DesktopError.unavailable }
            let local = owned(node)
            if !local {
                guard kind == .safari, path == ["AXWindow", "AXSplitGroup", "AXTabGroup", "AXGroup"],
                      AXUIElementSetMessagingTimeout(node, 0.08) == .success else { throw DesktopError.unavailable }
            }
            guard let role = read(node, "AXRole") as? String else { throw DesktopError.unavailable }
            if !local {
                let page = try pageBridge(node, root: root, path: path, role: role)
                pending.append((page, path + [role]))
                continue
            }
            switch role {
            case "AXSheet", "AXDialog": throw DesktopError.window
            case "AXWebArea", "AXToolbar", "AXMenu", "AXTextField", "AXButton", "AXStaticText": continue
            case "AXTextArea":
                if kind == .textEdit { fields.append(node) }
                continue
            case "AXOpaqueProviderGroup" where kind == .safari:
                let strip = try safariStrip(node, root: root)
                if !strip.isEmpty { groups.append(strip) }
                continue
            case "AXTabGroup":
                let tabs = try elements(node, "AXTabs", required: kind != .safari)
                if !tabs.isEmpty { groups.append(tabs) }
                else if kind != .safari { throw DesktopError.unavailable }
            case "AXScrollBar":
                switch read(node, "AXOrientation") as? String {
                case "AXVerticalOrientation":
                    if kind == .safari {
                        guard let parent = child(node, "AXParent"),
                              read(parent, "AXRole") as? String == "AXScrollArea" else { continue }
                        let siblings = try elements(parent, "AXChildren", required: true)
                        guard siblings.contains(where: { read($0, "AXRole") as? String == "AXWebArea" }) else { continue }
                    }
                    bars.append(node)
                case "AXHorizontalOrientation": break
                default: throw DesktopError.unavailable
                }
                continue
            default: break
            }
            let children = try elements(node, "AXChildren")
            guard children.count + pending.count + visited <= 180 else { throw DesktopError.unavailable }
            let nested = path + [role]
            pending.append(contentsOf: children.map { ($0, nested) })
        }
        var tabs = [Int](), selected: Int?, bar: Int?, position: Double?, editor: Int?
        if groups.count == 1, let group = groups.first, group.count <= 64 {
            var active = [Int]()
            var candidates = [Int]()
            for (i, tab) in group.enumerated() {
                guard read(tab, "AXRole") as? String == "AXRadioButton",
                      let value = read(tab, "AXValue") as? Int, (0...1).contains(value) else { throw DesktopError.unavailable }
                if value == 1 { active.append(i) }
                candidates.append(try id(tab))
            }
            if active.count == 1, Set(candidates).count == group.count {
                tabs = candidates
                selected = active[0]
            }
        }
        var scrollStep: Double?
        if bars.count == 1, let node = bars.first, let n = read(node, "AXValue") as? NSNumber,
           let delta = pageStep(for: node), (0...1).contains(n.doubleValue) {
            scrollStep = delta
            bar = try id(node)
            position = n.doubleValue
        }
        if kind == .textEdit, fields.count == 1, let node = fields.first,
           read(node, "AXNumberOfCharacters") as? Int == 0, read(node, "AXValue") as? String == "",
           initial.unsaved, read(node, "AXEnabled") as? Bool == true {
            editor = try id(node)
        }
        guard try document(self.root()) == initial else { throw DesktopError.changed }
        try checkDeadline()
        return DesktopState(title: initial.title, document: initial.fingerprint, tabs: tabs, selection: selected,
                            scrollbar: bar, position: position, emptyEditor: editor, windowIdentity: windowIdentity,
                            scrollStep: scrollStep)
    }

    func inspect() throws -> DesktopState {
        deadline = .now + .milliseconds(350)
        return try scan()
    }

    // Attribute and writability queries can block while the user switches windows.
    private func confirm(_ node: AXUIElement, in state: DesktopState) throws {
        let current = try document(root())
        guard current.title == state.title, current.fingerprint == state.document,
              let parent = child(node, "AXWindow"), let window, CFEqual(parent, window),
              owned(node) else { throw DesktopError.changed }
        try checkDeadline()
    }

    private func set(_ node: AXUIElement, _ attribute: String, _ value: CFTypeRef, in state: DesktopState) throws {
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(node, attribute as CFString, &writable) == .success,
              writable.boolValue else { throw DesktopError.unavailable }
        try confirm(node, in: state)
        guard AXUIElementSetAttributeValue(node, attribute as CFString, value) == .success
        else { throw DesktopError.unverified }
    }

    func perform(_ step: DesktopStep, before: DesktopState, target: Double) throws {
        guard try inspect() == before, try before.destination(step) == target else { throw DesktopError.changed }
        if step.tab {
            let button = identities[before.tabs[Int(target)]]
            guard canPress(button) else { throw DesktopError.unavailable }
            try confirm(button, in: before)
            guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            else { throw DesktopError.unverified }
        } else if let bar = before.scrollbar {
            try set(identities[bar], "AXValue", NSNumber(value: target), in: before)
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
        try set(editor, "AXSelectedText", text as CFString, in: before)
        deadline = .now + .milliseconds(150)
        guard let actual = read(editor, "AXValue") as? String, actual.utf8.elementsEqual(text.utf8),
              (try? confirm(editor, in: before)) != nil else { throw DesktopError.unverified }
    }
}
