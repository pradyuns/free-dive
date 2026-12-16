import Foundation

actor TestSurface: DesktopSurface {
    enum Mode { case normal, drift, ignore, wrong, pause, failedReadback }
    let mode: Mode
    var actions = [DesktopStep]()
    var body = ""
    var document = 7
    var title = "Untitled"
    var identity = UUID()
    var position = 0.4
    var index = 1
    init(_ mode: Mode = .normal) { self.mode = mode }

    func inspect() -> DesktopState {
        DesktopState(title: title, document: document, tabs: [4, 5, 6], selection: index, scrollbar: 10,
                     position: position, emptyEditor: body.isEmpty ? 9 : nil, windowIdentity: identity, scrollStep: 0.15)
    }

    func changeWindow() { identity = UUID(); document += 1 }
    func scrollByHand(_ value: Double) { position = value }
    func changeTitle() { title = "Loaded"; document += 1 }

    func perform(_ step: DesktopStep, before: DesktopState, target: Double) throws {
        guard inspect() == before else { throw DesktopError.changed }
        try Task.checkCancellation()
        actions.append(step)
        if mode == .ignore || mode == .pause { return }
        if step.tab { index = Int(target) }
        else { position = mode == .wrong ? 0.01 : target }
        if mode == .drift { document += 1 }
    }

    func write(_ text: String, before: DesktopState) throws {
        guard before == inspect(), body.isEmpty else { throw DesktopError.notEmpty }
        body = text
        if mode == .failedReadback { throw DesktopError.unverified }
    }
}

@MainActor
func checkDesktop(_ bridge: String) async throws {
    try PilotVisual.check()
    try await PilotPlanner.check()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let model = try Pilot(path: bridge, log: file)
    defer { model.shutdown() }

    func settle() async throws {
        let end = ContinuousClock.now + .seconds(3)
        while model.busy && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        precondition(!model.busy)
    }
    func run(_ text: String) async throws {
        try await Task.sleep(for: .milliseconds(2))
        model.command = text
        model.submit()
        try await settle()
    }
    model.choose(.sample)
    let target = TestSurface()
    try await run("Send a message to Alice saying test")
    precondition(model.review)
    model.choose(.textEdit)
    precondition(!model.review)
    model.attach(target, state: await target.inspect(), kind: .textEdit)
    try await run("Scroll down then next tab then previous tab then scroll up")
    let actions = await target.actions
    precondition(actions == [.down, .next, .previous, .up], "Full plan failed")
    for invalid in ["Do not scroll down", "next tap", "scroll down then send", "next tab?", "tap",
                    "scroll down then scroll down then scroll up then scroll up then next tab"] {
        try await run(invalid)
        let current = await target.actions
        precondition(current == actions && model.proposal.isEmpty)
    }
    try await run("Draft text Exact test payload!")
    let before = await target.body
    precondition(before.isEmpty && model.pendingText == "Exact test payload!")
    await target.changeWindow()
    model.insertDraft(model.reviewID ?? UUID())
    try await settle()
    let afterChange = await target.body
    precondition(afterChange.isEmpty)
    model.attach(target, state: await target.inspect(), kind: .textEdit)
    try await run("Draft text Exact test payload!")
    model.insertDraft(model.reviewID ?? UUID())
    try await settle()
    let after = await target.body
    precondition(after == "Exact test payload!" && model.connection == nil && model.sendCount == 0)

    let uncertain = TestSurface(.failedReadback)
    model.attach(uncertain, state: await uncertain.inspect(), kind: .textEdit)
    try await run("Draft text test")
    model.insertDraft(model.reviewID ?? UUID())
    try await settle()
    model.insertDraft(model.reviewID ?? UUID())
    let contents = await uncertain.body
    precondition(contents == "test" && model.connection == nil && model.status.contains("may already"))
    model.attach(uncertain, state: await uncertain.inspect(), kind: .textEdit)
    try await run("Draft text replacement")
    precondition(model.pendingText.isEmpty)

    let speech = TestSurface()
    model.choose(.safari)
    model.attach(speech, state: await speech.inspect(), kind: .safari)
    try await Task.sleep(for: .milliseconds(2))
    model.accept("Next tab", for: model.turn, voice: true)
    let pending = await speech.actions
    precondition(pending.isEmpty && model.proposal == "next tab")
    try await Task.sleep(for: .milliseconds(2))
    model.useProposal(model.proposalID)
    try await settle()
    let approved = await speech.actions
    precondition(approved == [.next])
    model.choose(.textEdit)
    for mode in [TestSurface.Mode.drift, .ignore, .wrong] {
        let subject = TestSurface(mode)
        model.attach(subject, state: await subject.inspect(), kind: .textEdit)
        try await run("Scroll down then next tab")
        let seen = await subject.actions
        precondition(seen == [.down] && model.connection == nil, "Continued after unverified result")
    }
    let paused = TestSurface(.pause)
    model.attach(paused, state: await paused.inspect(), kind: .safari)
    model.command = "Scroll up then next tab"
    model.submit()
    let limit = ContinuousClock.now + .seconds(2)
    while await paused.actions.isEmpty && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(2)) }
    model.stop()
    try await Task.sleep(for: .milliseconds(40))
    let seen = await paused.actions
    precondition(seen == [.up] && !model.busy)
    let planning = TestSurface()
    model.choose(.safari)
    model.attach(planning, state: await planning.inspect(), kind: .safari)
    let synthetic: Pilot.Planner = { text, model, key in
        try await PilotPlanner.plan(request: text, model: model, key: key) { _, stream in
            let events = [
                #"{"choices":[{"index":0,"delta":{"role":"assistant","content":"[\"scroll "}}]}"#,
                #"{"choices":[{"index":0,"delta":{"content":"down\"]"},"finish_reason":"stop"}]}"#,
                "[DONE]"
            ]
            for event in events {
                for byte in ("data: " + event + "\n\n").utf8 { try stream.receive(byte) }
            }
        }
    }
    model.suggest("private request", apiModel: "fake/model", key: "fake-key", planner: synthetic)
    try await settle()
    let unapproved = await planning.actions
    precondition(model.proposal == "scroll down" && unapproved.isEmpty)
    model.useProposal(model.proposalID)
    try await settle()
    let executed = await planning.actions
    precondition(executed == [.down] && model.proposal.isEmpty)
    model.suggest("private request", apiModel: "fake/model", key: "fake-key", planner: synthetic)
    model.stop()
    try await Task.sleep(for: .milliseconds(20))
    let stopped = await planning.actions
    precondition(stopped == executed && model.proposal.isEmpty)

    var creations = [(PilotTarget, String)]()
    model.createDocument = { kind, text in
        creations.append((kind, text))
        return .verified
    }
    model.choose(.notes)
    try await run("Make a note that says Pick up coffee")
    precondition(model.pendingText == "Pick up coffee" && creations.isEmpty, "Natural note wording failed")
    model.stop()
    precondition(NewDocument.body("New note saying Meet Alex", target: .notes, connected: false) == "Meet Alex")
    precondition(NewDocument.body("Create a new document with the text Hello", target: .textEdit, connected: false) == "Hello")
    precondition(NewDocument.body("Create a note saying Hello", target: .textEdit, connected: false) == nil)
    precondition(NewDocument.body("Draft text Hello", target: .textEdit, connected: true) == nil)
    let noteBody = "hello & <b>world</b>"
    precondition(NewDocument.payload(noteBody, .notes) == "<div>hello &amp; &lt;b&gt;world&lt;/b&gt;</div>")
    try await run("Create a note saying " + noteBody)
    precondition(model.createsNew && model.pendingText == noteBody && creations.isEmpty)
    model.stop()
    model.insertDraft(model.reviewID ?? UUID())
    try await run("Do not create a note saying hello")
    precondition(model.pendingText.isEmpty && creations.isEmpty)
    model.choose(.notes)
    model.accept("Create a note saying pick up coffee", for: model.turn, voice: true)
    precondition(model.pendingText == "pick up coffee" && creations.isEmpty)
    model.insertDraft(model.reviewID ?? UUID())
    model.insertDraft(model.reviewID ?? UUID())
    try await settle()
    precondition(creations.count == 1 && creations[0].0 == .notes && creations[0].1 == "pick up coffee")
    try await run("New note hello")
    model.choose(.textEdit)
    model.insertDraft(model.reviewID ?? UUID())
    try await run("Create a document saying hello")
    precondition(model.createsNew && creations.count == 1)
    model.insertDraft(model.reviewID ?? UUID())
    try await settle()
    precondition(creations.count == 2 && creations[1].0 == .textEdit && creations[1].1 == "hello")
    precondition(model.sendCount == 0)
    print("New note and document checks passed with simulated destinations")
    let log = try String(contentsOf: file, encoding: .utf8)
    precondition(!log.contains("coffee") && !log.contains("hello"))
    precondition(log.contains("unverified") && !log.contains("Untitled"))
    precondition(!log.contains("payload") && !log.contains("Alice") && !log.contains("scroll"))
    precondition(!log.contains("private request") && !log.contains("fake-key"))
    precondition(log.components(separatedBy: "stepVerified").count == 7)
    let ordinary = TestSurface()
    model.attach(ordinary, state: await ordinary.inspect(), kind: .safari)
    try await run("Scroll down")
    await ordinary.scrollByHand(0.72)
    try await run("Scroll up")
    guard await ordinary.actions == [.down, .up], let position = model.connection?.position,
          abs(position - 0.57) < 0.0001 else { throw Failure("A manual scroll blocked a fresh command") }
    await ordinary.changeTitle()
    try await run("Next tab")
    guard await ordinary.actions == [.down, .up, .next] else { throw Failure("Title change disconnected the window") }
    await ordinary.changeWindow()
    try await run("Previous tab")
    guard await ordinary.actions == [.down, .up, .next], model.connection == nil else {
        throw Failure("A fresh command followed a replacement window")
    }

    let proposed = TestSurface()
    model.attach(proposed, state: await proposed.inspect(), kind: .safari)
    model.accept("Next tab", for: model.turn, voice: true)
    await proposed.changeTitle()
    try await Task.sleep(for: .milliseconds(3))
    model.useProposal(model.proposalID)
    try await settle()
    guard await proposed.actions.isEmpty, model.connection == nil else {
        throw Failure("A reviewed proposal silently followed a page change")
    }
    print("Manual scroll, title change, stale preview and replacement window checks passed")
    print("Verified four ordered steps, cancellation, changed window, no-op, wrong readback, draft and privacy checks")
}
