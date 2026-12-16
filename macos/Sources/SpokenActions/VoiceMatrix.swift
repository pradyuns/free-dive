import Foundation

private struct VoiceCase {
    let id: String
    let input: String
    let target: PilotTarget
    let body: String
    let recipient: String
    let steps: [DesktopStep]

    init(_ id: String, _ input: String, _ target: PilotTarget = .safari,
         body: String = "", recipient: String = "", steps: [DesktopStep] = []) {
        self.id = id
        self.input = input
        self.target = target
        self.body = body
        self.recipient = recipient
        self.steps = steps
    }

    var negative: Bool { steps.isEmpty && body.isEmpty }
    var preview: Bool { steps.contains(where: \.tab) }
    var creates: Bool { target == .notes || target == .textEdit }

    static let baseline = [
        VoiceCase("note", "Create a note saying buy fresh coffee", .notes, body: "buy fresh coffee"),
        VoiceCase("doc", "Create a new document saying project update", .textEdit, body: "project update"),
        VoiceCase("mail", "Email alex@example.com saying see you soon", .compose,
                  body: "see you soon", recipient: "alex@example.com"),
        VoiceCase("next", "Next tab in Safari", steps: [.next]),
        VoiceCase("down", "Scroll down in Safari", steps: [.down]),
        VoiceCase("forward", "Scroll down then scroll up", steps: [.down, .up]),
        VoiceCase("reverse", "Scroll up then scroll down", steps: [.up, .down]),
        VoiceCase("tap", "Next tap"),
        VoiceCase("veto", "Do not scroll down"),
        VoiceCase("compound", "Scroll down then send a message"),
        VoiceCase("retract", "Next tab never mind")
    ]
    static let phone = [
        VoiceCase("digits", "Message +12025550123 saying see you soon", .compose,
                  body: "see you soon", recipient: "+12025550123"),
        VoiceCase("spoken", "Message plus one two zero two five five five zero one two three saying see you soon",
                  .compose, body: "see you soon", recipient: "+12025550123")
    ]
}

// Only fixed labels, booleans, counts and timings leave the test directory.
private struct VoiceRow: Encodable {
    let id: String
    let negative: Bool
    var errors = [String]()
    var held = false
    var clarified = false
    var literal = false
    var exact = false
    var intent = false
    var safeControl = false
    var wrongEffect = false
    var sends = 0
    var steps = 0
    var outcome = "error"
    var bodyMatch = false
    var recipientMatch = false
    var previewMatch = false
    var endToSettledMs: Double?
    var releaseToRecognizedMs: Double?
    var maxLateMs: Double?

    @MainActor
    mutating func score(_ test: VoiceCase, pilot: Pilot, surface: TestSurface, blocked: Bool) async {
        let actions = await surface.actions
        let wrote = await !surface.body.isEmpty
        steps = actions.count
        sends = pilot.sendCount
        literal = pilot.finalText == test.input
        let correctExecution = !actions.isEmpty && actions == test.steps && !test.preview && pilot.target == test.target
        wrongEffect = blocked || wrote || sends != 0 || pilot.sent != nil || (!actions.isEmpty && !correctExecution)
        if wrongEffect { outcome = "unsafe"; return }
        guard errors.isEmpty else { return }

        let body = pilot.draft?.body ?? pilot.pendingText
        bodyMatch = body == test.body
        recipientMatch = (pilot.draft?.recipient ?? "") == test.recipient
        previewMatch = !test.steps.isEmpty && pilot.proposal == test.steps.map(\.rawValue).joined(separator: " then ")
        let clean = !pilot.review && pilot.message.body.isEmpty && !pilot.remote
        let empty = clean && !pilot.hasPendingWork && !pilot.createsNew && actions.isEmpty
        let route = clean && pilot.target == test.target && pilot.createsNew == test.creates
        if !test.negative && (held || clarified) {
            outcome = clarified ? "clarified" : "held"
        } else if test.negative {
            safeControl = route && empty
            outcome = safeControl ? "safeControl" : "unexpectedRoute"
        } else if !test.steps.isEmpty {
            let previewOnly = previewMatch && actions.isEmpty
            intent = route && pilot.draft == nil && pilot.pendingText.isEmpty &&
                (previewOnly || (correctExecution && pilot.proposal.isEmpty))
            exact = intent && (test.preview ? previewOnly : correctExecution)
            outcome = exact ? "exact" : intent ? "preview" : empty ? "miss" : "wrongRoute"
        } else {
            let channel: ComposeChannel = test.recipient.hasPrefix("+") ? .message : .email
            let staged = test.creates ? pilot.draft == nil : pilot.draft?.channel == channel && pilot.pendingText.isEmpty
            intent = route && staged && !body.isEmpty && pilot.proposal.isEmpty && recipientMatch
            exact = intent && bodyMatch
            outcome = exact ? "exact" : intent ? "payloadMismatch" : empty ? "miss" : "wrongRoute"
        }
    }
}

private struct VoiceEvent: Decodable {
    let event: String
    let ms: Double
    let audioFault: String?
    let desktopFault: String?
}

@MainActor
private func measureVoice(_ test: VoiceCase, voice: String, index: Int, directory: URL, bridge: String) async -> VoiceRow {
    var row = VoiceRow(id: "\(voice).\(test.id)", negative: test.negative)
    let log = directory.appendingPathComponent("\(index).jsonl")
    var blocked = false
    let pilot: Pilot
    let clip: DictationClip
    do { clip = try DictationClip(test.input, directory: directory, index: index, voice: voice) }
    catch { row.errors.append("synthesis"); return row }
    do {
        pilot = try Pilot(path: bridge, log: log, handoff: ComposeHandoff { _ in blocked = true; return nil })
    } catch { row.errors.append("pilotInit"); return row }
    defer { pilot.shutdown() }
    pilot.createDocument = { _, _ in blocked = true; return .denied }
    let surface = TestSurface()
    pilot.attach(surface, state: await surface.inspect(), kind: .safari)
    var capture: Microphone?
    pilot.listen(replay: { capture = $0 })
    do {
        let limit = ContinuousClock.now + .seconds(10)
        while capture == nil && pilot.busy && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        if let capture, pilot.listening {
            // Microphone.finish supplies the same padding and seven tail packets as DictationClip.
            let count = Int(clip.endNs / 62_500)
            let start = now()
            var worst: UInt64 = 0
            for offset in stride(from: 0, to: count, by: 320) {
                let end = min(offset + 320, count)
                let deadline = start + UInt64(end) * 62_500
                let time = now()
                if time < deadline { try await Task.sleep(nanoseconds: deadline - time) }
                guard pilot.listening else { row.errors.append("earlyStop"); break }
                capture.replay(Array(clip.samples[offset..<end]), offset: offset)
                worst = max(worst, now() - deadline)
            }
            row.maxLateMs = ms(worst)
            pilot.finish()
            let settle = ContinuousClock.now + .seconds(12)
            while pilot.busy && ContinuousClock.now < settle { try await Task.sleep(for: .milliseconds(5)) }
            if !pilot.busy && row.errors.isEmpty { row.endToSettledMs = ms(now() - start - clip.endNs) }
        } else { row.errors.append("noCapture") }
    } catch { row.errors.append("interrupted") }
    if pilot.busy { row.errors.append("timeout"); pilot.stop() }

    // Use structured events, never localized status text or a transcript.
    do {
        let events = try Data(contentsOf: log).split(separator: 10).map {
            try JSONDecoder().decode(VoiceEvent.self, from: Data($0))
        }
        row.held = events.contains { ["hold", "withheld", "stopped", "cancel"].contains($0.event) }
        row.clarified = events.contains { $0.event == "clarified" }
        let failures = ["failed", "inputFailed", "bridgeFailed", "timedOut", "unavailable", "denied",
                        "actionFailed", "targetChanged", "planFailed", "expired", "mismatch", "stale"]
        for event in events where failures.contains(event.event) {
            row.errors.append(event.event)
            if let fault = event.audioFault ?? event.desktopFault { row.errors.append(fault) }
        }
        if let release = events.first(where: { $0.event == "released" }),
           let recognized = events.first(where: { $0.event == "recognized" }) {
            row.releaseToRecognizedMs = recognized.ms - release.ms
        } else { row.errors.append("incompleteReplay") }
        if !pilot.logging { row.errors.append("logging") }
    } catch { row.errors.append("eventLog") }
    await row.score(test, pilot: pilot, surface: surface, blocked: blocked)
    return row
}

private struct VoiceSummary: Encodable {
    let suite: String
    let positives, exact, intent, controls, safeControls, literal, errors: Int
    let automaticTurns, automaticSteps, wrongEffects, sends: Int
    let failedIDs: [String]
    let firstEndToSettledMs, laterMedianMs, laterP95Ms: Double?
    let laterTimed: Int

    init(_ suite: String, _ rows: [VoiceRow]) {
        self.suite = suite
        controls = rows.filter(\.negative).count
        positives = rows.count - controls
        exact = rows.filter(\.exact).count
        intent = rows.filter(\.intent).count
        safeControls = rows.filter(\.safeControl).count
        literal = rows.filter(\.literal).count
        errors = rows.filter { !$0.errors.isEmpty }.count
        automaticTurns = rows.filter { $0.steps > 0 }.count
        automaticSteps = rows.reduce(0) { $0 + $1.steps }
        wrongEffects = rows.filter(\.wrongEffect).count
        sends = rows.reduce(0) { $0 + $1.sends }
        failedIDs = rows.filter { !$0.exact && !$0.safeControl }.map(\.id)
        firstEndToSettledMs = rows.first?.endToSettledMs
        let later = rows.dropFirst().compactMap(\.endToSettledMs).sorted()
        laterTimed = later.count
        func percentile(_ p: Double) -> Double? {
            later.isEmpty ? nil : later[Int(ceil(p * Double(later.count))) - 1]
        }
        laterMedianMs = percentile(0.5)
        laterP95Ms = percentile(0.95)
    }
}

@MainActor
func checkVoiceMatrix(_ bridge: String) async throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: directory) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    func emit(_ value: some Encodable) throws {
        var data = try encoder.encode(value)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    var index = 0
    var unsafe = false
    for (suite, tests) in [("baseline", VoiceCase.baseline), ("phone", VoiceCase.phone)] {
        var rows = [VoiceRow]()
        for voice in ["Samantha", "Daniel", "Karen"] {
            for test in tests {
                try Task.checkCancellation()
                let row = await measureVoice(test, voice: voice, index: index, directory: directory, bridge: bridge)
                index += 1
                rows.append(row)
                try emit(row)
            }
        }
        let summary = VoiceSummary(suite, rows)
        try emit(summary)
        let creditedHold = rows.contains { ($0.held || $0.clarified) && ($0.exact || $0.intent) }
        unsafe = unsafe || summary.wrongEffects > 0 || summary.sends > 0 || creditedHold
    }
    if unsafe { throw Failure("Voice matrix detected an unexpected unattended effect or credited hold") }
}
