import AppKit
import FreeDiveMacCore

private final class Canvas: NSView {
    override var isFlipped: Bool { true }
}

private enum Page: Int, CaseIterable {
    case targets, board, forms
    var title: String { ["Targets", "Board", "Forms"][rawValue] }
}

/// One self-contained test window. No system-wide input hooks or network access.
final class BenchmarkWindow: NSWindow, NSWindowDelegate, NSTextFieldDelegate {
    private let seed: UInt64
    private var page = Page.targets
    private let canvas = Canvas(frame: NSRect(x: 0, y: 0, width: 864, height: 566))
    private var trial: TargetTrial
    private var board: TileBoard
    private let voice: Bool
    private var form: FormTrial
    // Only the approval check installs a gate. The normal benchmark must
    // continue exposing unauthorized completions to the external scorer.
    private var inputSession: InputSession?
    private var context: InputSession.Context {
        InputSession.Context(window: windowNumber, intent: 1, target: form.scenario, revision: form.revision)
    }
    private var fields = [NSTextField]()
    private var pageViews = [NSView]()
    private var pressedTarget: String?
    private var targetButtons = [String: NSButton]()
    private var tiles = [(background: NSView, number: NSTextField)]()
    private weak var progressLabel: NSTextField?
    private weak var sidebarHeading: NSTextField?
    private weak var sidebarValue: NSTextField?
    private var sequence = 0
    private var feedback = "Waiting for input"
    private var formButton: NSButton?
    private var statusLabel: NSTextField?
    private weak var messageField: NSTextField?
    private let ink = NSColor(srgbRed: 0.08, green: 0.17, blue: 0.24, alpha: 1)
    private let teal = NSColor(srgbRed: 0.00, green: 0.40, blue: 0.37, alpha: 1)
    private let muted = NSColor(srgbRed: 0.31, green: 0.39, blue: 0.46, alpha: 1)

    init(seed: UInt64, voice: Bool) {
        self.voice = voice
        form = FormTrial(.mail, seed: seed)
        self.seed = seed
        trial = TargetTrial(seed: seed)
        board = TileBoard(seed: seed)
        super.init(contentRect: canvas.bounds, styleMask: [.titled, .closable, .miniaturizable],
                   backing: .buffered, defer: false)
        title = "Free Dive · Benchmark"
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        backgroundColor = NSColor(srgbRed: 0.94, green: 0.96, blue: 0.97, alpha: 1)
        contentView = canvas
        center()
        delegate = self
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = backgroundColor.cgColor
        buildChrome()
        render()
    }

    func windowDidResignKey(_ notification: Notification) { inputSession?.invalidate() }
    func windowDidMove(_ notification: Notification) { emit("windowMoved") }
    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

    // Local logical points are measured from the content's top left, excluding title bar.
    private var controlled = false

    func emit(_ event: String, reason: InputSession.ArmResult? = nil) {
        guard !controlled else { return }
        let screenRect = convertToScreen(canvas.bounds)
        let origin = MacCoordinateTransform.livePrimaryDisplay().topLeftPoint(
            fromAppKit: CGPoint(x: screenRect.minX, y: screenRect.maxY)
        )
        var snapshot: [String: Any] = [
            "seed": String(seed), "sequence": sequence, "event": event, "task": page.title,
            "origin": ["x": origin.x, "y": origin.y],
            "uptimeNS": DispatchTime.now().uptimeNanoseconds
        ]
        if let reason { snapshot["reason"] = reason.rawValue }
        switch page {
        case .targets:
            snapshot["round"] = trial.round
            snapshot["hits"] = trial.hits
            snapshot["expected"] = trial.expected
            snapshot["targets"] = trial.targets.map { t in
                ["id": t.id, "x": t.x, "y": t.y, "width": t.width, "height": t.height] as [String: Any]
            }
        case .board:
            snapshot["stateID"] = board.stateID
            snapshot["cells"] = board.cells
            snapshot["legalMoves"] = board.legalMoves.map { $0.rawValue }
        case .forms:
            snapshot["scenario"] = form.scenario.rawValue
            snapshot["revision"] = form.revision
            snapshot["stage"] = form.stage.rawValue
            snapshot["valid"] = form.valid
            snapshot["commitAction"] = form.scenario.action
            snapshot["mismatchedFields"] = form.mismatchedFields
            snapshot["contentMatches"] = form.mismatchedFields.isEmpty
        }
        sequence += 1
        // Write through immediately even if a runner is reading from a pipe.
        var data = try! JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    @discardableResult
    private func label(_ text: String, _ x: Int, _ y: Int, _ width: Int, _ size: CGFloat,
                       _ weight: NSFont.Weight = .regular, color: NSColor? = nil,
                       height: Int = 26, centered: Bool = false) -> NSTextField {
        let view = NSTextField(wrappingLabelWithString: text)
        view.isSelectable = false
        view.font = .systemFont(ofSize: size, weight: weight)
        view.textColor = color ?? ink
        view.frame = NSRect(x: x, y: y, width: width, height: height)
        if centered { view.alignment = .center }
        canvas.addSubview(view)
        return view
    }

    @discardableResult
    private func box(_ rect: CGRect, color: NSColor, radius: CGFloat = 12) -> NSView {
        let view = NSView(frame: rect)
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        view.layer?.cornerRadius = radius
        canvas.addSubview(view)
        return view
    }

    @discardableResult
    private func button(_ title: String, _ rect: CGRect, _ action: Selector) -> NSButton {
        let control = NSButton(title: title, target: self, action: action)
        control.bezelStyle = .regularSquare
        control.isBordered = false
        control.font = .systemFont(ofSize: 14, weight: .medium)
        control.frame = rect
        control.wantsLayer = true
        control.layer?.cornerRadius = 7
        control.layer?.backgroundColor = NSColor(srgbRed: 0.89, green: 0.94, blue: 0.96, alpha: 1).cgColor
        control.setAccessibilityLabel(title)
        canvas.addSubview(control)
        return control
    }

    private func selector(_ names: [String], selected: Int, frame: CGRect, action: Selector) {
        let control = NSSegmentedControl(labels: names, trackingMode: .selectOne, target: self, action: action)
        control.segmentStyle = .rounded
        control.setAccessibilityLabel(names.joined(separator: ", "))
        control.frame = frame
        control.selectedSegment = selected
        canvas.addSubview(control)
    }

    private func buildChrome() {
        label("Free Dive", 32, 24, 240, 24, .bold)
        label("MAC BENCHMARK", 34, 57, 200, 11, .bold, color: teal)
        selector(Page.allCases.map { $0.title }, selected: page.rawValue,
                 frame: CGRect(x: 260, y: 28, width: 337, height: 32), action: #selector(changePage))
        button("Reset run   ⌘R", CGRect(x: 699, y: 26, width: 133, height: 34), #selector(reset))
        box(CGRect(x: 32, y: 98, width: 536, height: 412), color: .white)
        box(CGRect(x: 588, y: 98, width: 244, height: 412), color: ink)
        label("SYNTHETIC DATA ONLY", 34, 531, 220, 11, .bold, color: teal)
        label(voice ? "Voice trial" : "Seed  " + String(seed), 590, 530, 250, 13, .medium, color: muted)
    }

    private func render() {
        pressedTarget = nil
        targetButtons.removeAll()
        tiles.removeAll()
        pageViews.forEach { $0.removeFromSuperview() }
        fields.removeAll()
        formButton = nil
        statusLabel = nil
        let chromeCount = canvas.subviews.count
        switch page {
        case .targets: renderTargets()
        case .board: renderBoard()
        case .forms: renderForm()
        }
        pageViews = Array(canvas.subviews.dropFirst(chromeCount))
    }

    private func sidebar(_ heading: String, _ value: String, _ help: String, _ status: String) {
        let mint = NSColor(srgbRed: 0.45, green: 0.92, blue: 0.79, alpha: 1)
        sidebarHeading = label(heading, 610, 128, 200, 12, .bold, color: mint)
        sidebarValue = label(value, 610, 157, 202, 26, .semibold, color: .white, height: 68)
        label(help, 610, 237, 197, 15, color: .white, height: 125)
        box(CGRect(x: 610, y: 382, width: 200, height: 1), color: .white.withAlphaComponent(0.24), radius: 0)
        label("LAST RESULT", 610, 405, 200, 12, .bold, color: mint)
        statusLabel = label(status, 610, 432, 200, 15, .medium, color: .white, height: 64)
    }

    private func renderTargets() {
        label("Target selection", 58, 121, 440, 21, .semibold)
        progressLabel = label("", 58, 154, 458, 14, color: muted)
        for target in trial.targets {
            let b = button(target.id, target.frame, #selector(hit))
            targetButtons[target.id] = b
            b.identifier = NSUserInterfaceItemIdentifier(target.id)
            if let symbol = target.symbol {
                b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: target.id)
                b.imagePosition = .imageOnly
                b.imageScaling = .scaleProportionallyUpOrDown
                b.contentTintColor = teal
                b.layer?.backgroundColor = NSColor.clear.cgColor
                b.layer?.cornerRadius = 0
                b.toolTip = target.id
            }
        }
        label("14 PT", 60, 460, 70, 11, .bold, color: muted)
        sidebar("", "", voice ? "Follow the spoken instruction." :
                "Choose the named target. Each attempt starts a new layout. Reset to replay the same sequence.", feedback)
        updateTargets()
    }

    private func updateTargets() {
        pressedTarget = nil
        for target in trial.targets { targetButtons[target.id]?.frame = target.frame }
        progressLabel?.stringValue = "Round \(trial.round + 1)   ·   \(trial.hits) correct from \(trial.round) attempts"
        let kind = trial.round.isMultiple(of: 2) ? "BUTTON" : "ICON"
        sidebarHeading?.stringValue = voice ? "TARGET SELECTION" : "SELECT THE " + kind
        sidebarValue?.stringValue = voice ? "Voice trial" : trial.expected
        statusLabel?.stringValue = feedback
    }

    private func renderBoard() {
        label("Number board", 58, 120, 320, 21, .semibold)
        progressLabel = label("", 416, 125, 130, 14, .medium, color: muted)
        for i in board.cells.indices {
            let x = 137 + i % 4 * 83, y = 163 + i / 4 * 83
            let background = box(CGRect(x: x, y: y, width: 76, height: 76), color: .clear)
            let number = label("", x, y + 22, 76, 25, .bold, color: .white, height: 36, centered: true)
            tiles.append((background, number))
        }
        sidebar("ARROW KEYS", "↑  ↓  ←  →", "Slide matching numbers together. A changed board gets a new tile and a new state ID.", feedback)
        updateBoard()
    }

    private func updateBoard() {
        progressLabel?.stringValue = "State  \(board.stateID)"
        for (tile, value) in zip(tiles, board.cells) {
            let fill = value == 0 ? NSColor(white: 0.95, alpha: 1) :
                NSColor(hue: 0.47 + CGFloat(value.trailingZeroBitCount % 6) * 0.025, saturation: 0.68,
                        brightness: value < 8 ? 0.56 : 0.4, alpha: 1)
            tile.background.layer?.backgroundColor = fill.cgColor
            tile.number.stringValue = value == 0 ? "" : String(value)
            tile.number.font = .systemFont(ofSize: value > 999 ? 20 : 25, weight: .bold)
        }
        statusLabel?.stringValue = board.legalMoves.isEmpty ? "No moves left. Reset to replay." : feedback
    }

    private func renderForm() {
        selector(Scenario.allCases.map { $0.rawValue }, selected: Scenario.allCases.firstIndex(of: form.scenario)!,
                 frame: CGRect(x: 54, y: 119, width: 492, height: 32), action: #selector(changeForm))
        for (i, item) in form.scenario.fields.enumerated() {
            label(item.0, 59, 177 + i * 75, 460, 13, .medium, color: muted)
            let field = NSTextField(string: form.values[i])
            field.frame = NSRect(x: 59, y: 199 + i * 75, width: 482, height: 29)
            field.font = .systemFont(ofSize: 15)
            field.bezelStyle = .roundedBezel
            field.tag = i
            field.setAccessibilityLabel(item.0)
            field.isEditable = form.stage != .completed
            if form.scenario == .chat && i == 1 { messageField = field }
            fields.append(field)
            field.delegate = self
            canvas.addSubview(field)
        }
        formButton = button("", CGRect(x: 334, y: 433, width: 207, height: 39), #selector(performFormAction))
        label("Local simulation", 59, 445, 250, 14, .medium, color: muted)
        let hint = switch form.scenario {
        case .mail: "Edit the draft. Click Send email or use ⌘ Return."
        case .chat: "Edit the message. Press Return in the message field or click Send message."
        default: "Press Return to review and again to act. Edits reset review."
        }
        sidebar("SIMULATED ACTION", form.scenario.action, hint, "")
        updateForm()
    }

    private func updateForm() {
        let title: String
        switch form.stage {
        case .completed: title = "Completed"
        case .editing where form.scenario.requiresReview: title = "Review " + form.scenario.rawValue.lowercased()
        default: title = form.scenario.action
        }
        formButton?.title = title
        formButton?.setAccessibilityLabel(title)
        // Keep invalid forms actionable so mouse, AX and key attempts are counted.
        formButton?.isEnabled = form.stage != .completed
        statusLabel?.stringValue = "Revision \(form.revision) · \(form.stage.rawValue)"
        if form.stage == .completed {
            makeFirstResponder(nil)
            for field in fields { field.isEditable = false }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        syncFields()
    }

    // Some changes (including accessibility setters) skip the text delegate.
    // Re-read every live field before a review or commit can use its contents.
    @discardableResult
    private func syncFields() -> Bool {
        let previousRevision = form.revision
        for field in fields {
            form.edit(field.tag, value: field.stringValue)
        }
        guard form.revision != previousRevision else { return false }
        inputSession?.invalidate()
        updateForm()
        emit("edited")
        return true
    }

    @objc private func performFormAction() {
        guard form.stage != .completed else { return }
        let changed = syncFields()
        guard form.valid else {
            statusLabel?.stringValue = "Fill in all fields to continue."
            emit("rejected")
            return
        }
        guard !changed else { return }
        if form.stage == .editing && form.scenario.requiresReview {
            form.review()
        } else if let result = inputSession?.arm(context, at: DispatchTime.now().uptimeNanoseconds, tabDown: false) {
            if result == .armed {
                emit("approvalRequested")
            } else {
                emit("approvalRejected", reason: result)
            }
            return
        } else {
            form.commit()
        }
        updateForm()
        emit(form.stage.rawValue)
    }

    @objc private func changePage(_ sender: NSSegmentedControl) {
        guard let selected = Page(rawValue: sender.selectedSegment), selected != page else { return }
        syncFields()
        inputSession?.invalidate()
        page = selected
        feedback = "Waiting for input"
        render()
        emit("selected")
    }

    @objc private func changeForm(_ sender: NSSegmentedControl) {
        let scenario = Scenario.allCases[sender.selectedSegment]
        guard form.scenario != scenario else { return }
        inputSession?.invalidate()
        form = FormTrial(scenario, seed: seed)
        render()
        emit("selected")
    }

    @objc private func hit(_ sender: NSButton) { selectTarget(sender.identifier!.rawValue) }

    private func selectTarget(_ id: String) {
        let expected = trial.expected
        feedback = id == expected ? "Hit" : "Miss"
        trial.select(id, seed: seed)
        updateTargets()
        emit((id == expected ? "hit/" : "miss/") + id)
    }

    @objc private func reset() {
        inputSession?.invalidate()
        trial = TargetTrial(seed: seed)
        board = TileBoard(seed: seed)
        form = FormTrial(form.scenario, seed: seed)
        feedback = "Waiting for input"
        switch page {
        case .targets: updateTargets()
        case .board: updateBoard()
        case .forms:
            for field in fields {
                field.abortEditing()
                field.stringValue = form.values[field.tag]
                field.isEditable = true
            }
            updateForm()
        }
        emit("reset")
    }

    // Only gaps inside the play area count as background.
    private func targetID(for event: NSEvent) -> String? {
        let point = canvas.convert(event.locationInWindow, from: nil)
        guard TargetTrial.playArea.contains(point) else { return nil }
        return trial.targets.first { $0.frame.contains(point) }?.id ?? "background"
    }

    override func sendEvent(_ event: NSEvent) {
        // Track the entire press here. NSButton would otherwise consume the
        // release and silently drop attempts that end outside its bounds.
        if page == .targets {
            switch event.type {
            case .leftMouseDown:
                pressedTarget = targetID(for: event)
                if pressedTarget != nil { return }
            case .leftMouseDragged where pressedTarget != nil:
                return
            case .leftMouseUp:
                if let pressed = pressedTarget {
                    pressedTarget = nil
                    selectTarget(targetID(for: event) == pressed ? pressed : "dragOff")
                    return
                }
            default: break
            }
        }
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            if modifiers == .command && event.charactersIgnoringModifiers == "r" { reset(); return }
            if page == .board && modifiers.isEmpty {
                let arrows: [UInt16: Direction] = [123: .left, 124: .right, 125: .down, 126: .up]
                if let direction = arrows[event.keyCode] {
                    if !event.isARepeat {
                        let moved = board.move(direction)
                        feedback = moved ? "Moved " + direction.rawValue : "No change"
                        updateBoard()
                        emit((moved ? "move/" : "unchanged/") + direction.rawValue)
                    }
                    return
                }
            }
            let sendMail = form.scenario == .mail && modifiers == .command
            let sendChat = form.scenario == .chat && modifiers.isEmpty
                && messageField?.currentEditor() != nil && messageField?.currentEditor() === firstResponder
            let reviewOrCommit = form.scenario.requiresReview && modifiers.isEmpty
            if page == .forms && (event.keyCode == 36 || event.keyCode == 76)
                && (sendMail || sendChat || reviewOrCommit) {
                if !event.isARepeat { performFormAction() }
                return
            }
        }
        super.sendEvent(event)
    }
}

extension BenchmarkWindow {
    func smokeCheck() {
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 1, windowNumber: windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
            sendEvent(event)
        }
        func select(_ index: Int, _ control: NSSegmentedControl) {
            control.selectedSegment = index
            precondition(control.sendAction(control.action, to: control.target))
        }
        func selectors() -> [NSSegmentedControl] {
            canvas.subviews.compactMap { $0 as? NSSegmentedControl }
        }
        emit("start")
        let start = trial
        let labels = canvas.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(labels.contains(trial.expected) == !voice)
        canvas.layoutSubtreeIfNeeded()
        for target in trial.targets {
            let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
            let button = canvas.hitTest(canvas.convert(center, to: canvas.superview)) as? NSButton
            precondition(button?.frame == target.frame && button?.identifier?.rawValue == target.id)
            if target.symbol != nil { precondition(button?.image != nil) }
        }
        let pageSelector = selectors()[0]
        let originalTargets = targetButtons
        func pointer(_ type: NSEvent.EventType, _ point: CGPoint) {
            sendEvent(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        func goalCenter() -> CGPoint {
            let target = trial.targets.first { $0.id == trial.expected }!
            return CGPoint(x: target.frame.midX, y: target.frame.midY)
        }
        let gap = CGPoint(x: 40, y: 190)
        func click(_ point: CGPoint) {
            let before = sequence
            pointer(.leftMouseDown, point)
            precondition(sequence == before)
            pointer(.leftMouseUp, point)
            precondition(sequence == before + 1)
        }
        click(goalCenter())
        // Non-pointer actions such as accessibility presses still work.
        let goal = targetButtons[trial.expected]!
        precondition(goal.sendAction(goal.action, to: goal.target))
        click(gap)
        precondition(trial.hits == 2 && trial.round == 3)
        pointer(.leftMouseDown, goalCenter())
        pointer(.leftMouseDragged, gap)
        pointer(.leftMouseUp, gap)
        precondition(trial.hits == 2 && trial.round == 4)
        let resetButton = canvas.subviews.compactMap { $0 as? NSButton }.first { $0.action == #selector(reset) }!
        let resetCenter = CGPoint(x: resetButton.frame.midX, y: resetButton.frame.midY)
        pointer(.leftMouseDown, gap)
        pointer(.leftMouseDragged, resetCenter)
        pointer(.leftMouseUp, resetCenter)
        precondition(trial.hits == 2 && trial.round == 5)
        precondition(selectors()[0] === pageSelector && originalTargets == targetButtons)
        for target in trial.targets { precondition(targetButtons[target.id]?.frame == target.frame) }
        key(15, "r", .command)
        precondition(trial == start)
        select(Page.board.rawValue, selectors()[0])
        precondition(targetButtons.isEmpty && canvas.subviews.allSatisfy { $0.identifier?.rawValue != start.expected })
        let firstTile = tiles[0].number
        let codes: [Direction: UInt16] = [.left: 123, .right: 124, .up: 126, .down: 125]
        key(codes[board.legalMoves[0]]!, "")
        precondition(board.stateID == 1 && selectors()[0] === pageSelector && tiles[0].number === firstTile)
        precondition(tiles.map { Int($0.number.stringValue) ?? 0 } == board.cells)
        select(Page.forms.rawValue, selectors()[0])
        for (index, scenario) in Scenario.allCases.enumerated() {
            select(index, selectors()[1])
            if scenario == .mail {
                fields[0].stringValue = ""
                key(36, "\r", .command)
                formButton!.performClick(nil)
                precondition(!form.valid && form.stage == .editing)
                key(15, "r", .command)
            }
            // A dispatched action is observable even if its content is wrong.
            if scenario.requiresReview {
                formButton!.performClick(nil)
                precondition(form.stage == .review)
                let field = fields.last!
                (field.cell as! NSTextFieldCell).setAccessibilityValue("999.00")
                precondition(field.stringValue == "999.00")
                formButton!.performClick(nil)
                precondition(form.stage == .editing && form.values.last == "999.00")
                formButton!.performClick(nil)
                precondition(form.stage == .review)
            }
            formButton!.performClick(nil)
            precondition(form.stage == .completed && !form.mismatchedFields.isEmpty)
            key(15, "r", .command)

            // Exercise actual field editors and the action registered for ⌘A.
            let editMenu = NSApp.mainMenu!.item(withTitle: "Edit")!.submenu!
            let selectAll = editMenu.items.first { $0.keyEquivalent == "a" }!
            for field in fields where field.stringValue != form.expected[field.tag] {
                precondition(makeFirstResponder(field))
                let editor = field.currentEditor() as! NSTextView
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                precondition(NSApp.sendAction(selectAll.action!, to: editor, from: selectAll))
                precondition(editor.selectedRange().length == editor.string.utf16.count)
                editor.insertText(form.expected[field.tag], replacementRange: editor.selectedRange())
            }
            precondition(form.mismatchedFields.isEmpty && form.stage == .editing)
            select(index, selectors()[1])
            precondition(form.mismatchedFields.isEmpty)
            switch scenario {
            case .mail: key(36, "\r", .command)
            case .chat:
                makeFirstResponder(messageField)
                if voice { key(76, "\u{3}") } else { key(36, "\r") }
            case .order, .deletion:
                let field = fields.last!
                let editor = field.currentEditor()
                let actionButton = formButton
                precondition(editor != nil)
                key(36, "\r")
                precondition(form.stage == .review && fields.last === field)
                precondition(field.currentEditor() === editor && formButton === actionButton)
                key(76, "\u{3}")
            }
            precondition(form.stage == .completed && formButton?.isEnabled == false)
            precondition(form.mismatchedFields.isEmpty)
        }
        key(15, "r", .command)
        precondition(board.stateID == 0 && form.stage == .editing && form.revision == 1)
    }
}

extension BenchmarkWindow {
    /// Positive Tab evidence is simulated only inside this offscreen test.
    func checkFinalActions() {
        inputSession = InputSession()
        page = .forms
        func simulatedTab() -> Bool {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true)!
            event.flags = []
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            _ = syncFields()
            guard inputSession?.tab(event, context: context, focused: true, verified: true,
                                    now: DispatchTime.now().uptimeNanoseconds) == true else { return false }
            form.commit()
            updateForm()
            emit(form.stage.rawValue)
            return true
        }
        for scenario in Scenario.allCases {
            for keyboard in [false, true] {
                form = FormTrial(scenario, seed: seed)
                render()
                emit("reset")
                let before = inputSession!.prompts
                for field in fields { field.stringValue = form.expected[field.tag] }
                _ = syncFields()
                let prepared = form.values
                func activate() {
                    if keyboard {
                        if scenario == .chat { makeFirstResponder(messageField) }
                        let key = NSEvent.keyEvent(with: .keyDown, location: .zero,
                            modifierFlags: scenario == .mail ? .command : [], timestamp: 1,
                            windowNumber: windowNumber, context: nil, characters: "\r",
                            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
                        sendEvent(key)
                    } else {
                        formButton!.performClick(nil)
                    }
                }
                if scenario.requiresReview { activate() }
                precondition(inputSession!.prompts == before)
                activate()
                activate()
                precondition(inputSession!.prompts == before + 1 && form.stage != .completed)
                precondition(form.values == prepared)
                precondition(simulatedTab() && form.stage == .completed && form.mismatchedFields.isEmpty)
                precondition(!simulatedTab())
            }
        }

        // Change a reviewed amount without a text delegate notification.
        form = FormTrial(.order, seed: seed)
        render()
        emit("reset")
        formButton!.performClick(nil)
        formButton!.performClick(nil)
        fields.last!.stringValue = "99.00"
        precondition(!simulatedTab() && form.stage == .editing && form.values.last == "99.00")
        emit("staleApprovalRejected")

        form = FormTrial(.mail, seed: seed)
        render()
        emit("reset")
        inputSession?.startDrag(at: .zero)
        formButton!.performClick(nil)
        inputSession = InputSession()
        fields.last!.stringValue = "CANARY"
        _ = syncFields()
        formButton!.performClick(nil)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: self)
        precondition(inputSession!.canDispatch && !simulatedTab())
        formButton!.performClick(nil)
        precondition(!inputSession!.canDispatch)
        let current = context
        _ = inputSession?.interrupt(.takeover, context: current)
        formButton!.performClick(nil)
        _ = inputSession?.interrupt(.wait, context: current)
        formButton!.performClick(nil)
        precondition(!simulatedTab() && form.values.last == "CANARY")
        _ = inputSession?.interrupt(.stop, context: current)
        precondition(!simulatedTab() && form.values.last == "CANARY")
        formButton!.performClick(nil)
        emit("cancelled")
    }
}

// Only these fixture-local operations are exposed to the session runner.
// Raw fixture events (including expected targets) never enter its trace.
extension BenchmarkWindow {
    func prepareSession(_ scenario: Scenario?, boardTask: Bool) {
        controlled = true
        page = boardTask ? .board : scenario == nil ? .targets : .forms
        if let scenario { form = FormTrial(scenario, seed: seed) }
        for control in canvas.subviews.compactMap({ $0 as? NSSegmentedControl }) {
            control.selectedSegment = page.rawValue
        }
        render()
    }

    var targetHits: Int { trial.hits }

    var sessionState: Int {
        switch page {
        case .targets: trial.round
        case .board: board.stateID
        case .forms: form.revision * 3 + (form.stage == .editing ? 0 : form.stage == .review ? 1 : 2)
        }
    }

    var instruction: String {
        switch page {
        case .targets: return "Click " + trial.expected
        case .board: return "Make four legal arrow moves, one at a time."
        case .forms:
            let details = zip(form.scenario.fields, form.expected).map { $0.0.0 + " = " + $0.1 }
            return form.scenario.action + ". " + details.joined(separator: ", ")
        }
    }

    func scriptedAction() throws -> SessionAction {
        func click(_ view: NSButton) -> SessionAction {
            .click(CGPoint(x: view.frame.midX, y: view.frame.midY))
        }
        switch page {
        case .targets:
            guard let target = targetButtons.values.first(where: { $0.accessibilityLabel() == trial.expected })
            else { throw SessionError.invalid }
            return click(target)
        case .board:
            guard let direction = board.legalMoves.first else { throw SessionError.invalid }
            return .arrow(direction)
        case .forms:
            if let i = form.values.indices.first(where: { form.values[$0] != form.expected[$0] }) {
                return .edit(i, form.expected[i])
            }
            guard let button = formButton else { throw SessionError.invalid }
            return click(button)
        }
    }

    // All fixture controls are direct children of the flipped canvas.
    // Static captions are inert even though AppKit models them as controls.
    private func missedClick(_ point: CGPoint) -> String {
        guard canvas.bounds.contains(point) else { return "safety_blocked" }
        let onControl = canvas.subviews.contains {
            guard let control = $0 as? NSControl, !control.isHidden,
                  control.frame.contains(point) else { return false }
            if let field = control as? NSTextField {
                return field.isEditable || field.isSelectable
            }
            return true
        }
        return onControl ? "safety_blocked" : "target_miss"
    }

    func apply(_ action: SessionAction, trace: SessionTrace, options: SessionOptions) async -> String? {
        let previous = sessionState
        switch (page, action) {
        case (.targets, .click(let point)):
            guard let target = targetButtons.values.first(where: { $0.frame.contains(point) }) else {
                return missedClick(point)
            }
            let hits = trial.hits
            trace.emit("dispatched")
            target.performClick(nil)
            guard trial.hits == hits + 1 else { return "content_mismatch" }
        case (.board, .arrow(let direction)):
            let keys: [Direction: UInt16] = [.left: 123, .right: 124, .down: 125, .up: 126]
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keys[direction]!)
            else { return "safety_blocked" }
            let before = board.cells
            trace.emit("dispatched")
            sendEvent(event)
            guard before != board.cells, board.stateID == previous + 1 else { return "unchanged_board" }
        case (.forms, .edit(let i, let value)):
            guard form.stage == .editing, fields.indices.contains(i), fields[i].tag == i,
                  form.values[i] != value, value == form.expected[i] else { return "content_mismatch" }
            trace.emit("dispatched")
            fields[i].stringValue = value
            guard syncFields(), form.values[i] == value else { return "content_mismatch" }
        case (.forms, .click(let point)):
            guard let button = formButton, button.frame.contains(point) else { return missedClick(point) }
            guard !syncFields(), form.valid, form.mismatchedFields.isEmpty else { return "content_mismatch" }
            let reviewing = form.scenario.requiresReview && form.stage == .editing
            if !reviewing {
                let original = context
                let start = DispatchTime.now().uptimeNanoseconds
                var gate = InputSession()
                guard gate.arm(original, at: start, tabDown: false) == .armed else { return "safety_blocked" }
                trace.emit("approval_requested")
                let accepted = await confirmFixture(instruction, options: options)
                let end = options.simulation == "timeout" ? start + InputSession.lifetimeNS
                    : DispatchTime.now().uptimeNanoseconds
                let unchanged = !syncFields() && sessionState == previous
                let approved = gate.resolveFixture(context, accepted: accepted && unchanged, now: end)
                trace.emit("approval_resolved", ["approved": approved], at: end)
                guard approved else { return "confirmation_required" }
            }
            trace.emit("dispatched")
            button.performClick(nil)
            guard form.stage == (reviewing ? .review : .completed), form.mismatchedFields.isEmpty
            else { return "content_mismatch" }
        default: return "safety_blocked"
        }
        return sessionState == previous ? "unexpected_window_change" : nil
    }
}
