import AppKit
import CryptoKit
import FreeDiveMacCore

private struct Observation {
    let start: UInt64
    let preview: PausePreview?
    var cutNs: UInt64?
    var worst: UInt64 = 0
    var noSpeech = false
    var error: String?
    var final: Final?
}

// No reference clock, utterance length or transcript enters this loop. Only
// endpoint500 shortens silence. The production onset, noise and caps stay intact.
@MainActor
private func listen(_ mode: Mode, next: () -> [Int16]) async throws -> Observation {
    #if compiler(>=6.2)
    guard #available(macOS 26, *) else { throw SpeechPackets.Failure.unavailable }
    let packets = SpeechPackets()
    let recognition = Task {
        try await packets.transcript(locale: Locale(identifier: "en-US"), hints: [])
    }
    var detector = SpeechEndpointer(startNs: 0)
    var stamp: UInt64 = 0
    let start = now()
    var observation = Observation(start: start, preview: mode == .adaptive ? PausePreview() : nil)
    defer { observation.preview?.clear() }
    do {
        while true {
            let end = stamp + 20_000_000
            let deadline = start + end
            let time = now()
            if time < deadline { try await Task.sleep(nanoseconds: deadline - time) }
            let samples = next()
            try packets.append(startNs: stamp, samples: samples)
            observation.worst = max(observation.worst, now() - deadline)
            let energy = samples.reduce(Float.zero) { sum, sample in
                let amplitude = Float(sample) / 32768
                return sum + amplitude * amplitude
            }
            detector.push(rms: sqrt(energy / 320), startNs: stamp, endNs: end)
            observation.preview?.push(samples, start: start, end: end, voiced: detector.speechEndNs)
            stamp = end
            let fast = mode == .endpoint500 && detector.speechEndNs.map { end - $0 >= 500_000_000 } == true
            if detector.shouldStop(nowNs: end) || fast { break }
        }
        observation.cutNs = stamp
        if let voiced = detector.speechEndNs {
            guard stamp < SpeechEndpointer.maxNs else { throw Failure("capture cap") }
            try packets.release(expectedSamples: Int(stamp / 62_500))
            let text = try await recognition.value
            observation.final = Final(text: text, start: start, speechEnd: start + voiced,
                                      received: now(), maxLateMs: ms(observation.worst))
        } else {
            packets.cancel()
            recognition.cancel()
            _ = await recognition.result
            observation.noSpeech = true
        }
    } catch {
        packets.cancel()
        recognition.cancel()
        _ = await recognition.result
        observation.error = String(describing: error)
    }
    return observation
    #else
    throw Failure("dictation requires Swift 6.2+")
    #endif
}

private struct EndpointRecord: Encodable {
    let previews: [PreviewEvent]?
    let previewErrors: Int?
    let superseded: Int?
    let speechEndToPreviewMs: Double?
    let previewExact: Bool?
    let mode: String
    let phase: String
    let turn: String
    let transcript: String?
    let scope: String?
    let proposal: Message?
    let error: String?
    let falseEnd: Bool
    let exactIntent: Bool
    let verified: Bool
    let referenceEndMs: Double?
    let voiceSHA256: String
    let stopMs: Double?
    let maxLateMs: Double
    let speechEndToFinalMs: Double?
    let speechEndToVerifiedMs: Double?
}

@MainActor
func compareEndpoints(_ mode: Mode, directory: URL, bridgePath: String) async throws {
    let suite = try EndpointFixture.suite(directory: directory, controls: mode == .adaptive)
    NSApplication.shared.setActivationPolicy(.prohibited)
    let bridge = try IntentBridge(path: bridgePath)
    defer { bridge.close() }
    var records: [EndpointRecord] = []
    var unexpectedHolds = 0, failedProposals = 0
    for (index, fixture) in suite.enumerated() {
        let ui = Conversation(names: ["Sam", "Ben", "Alice", "Sam"])
        let revision = ui.revision
        let next = fixture.source()
        var delivered = 0
        let heard = try await listen(mode) {
            delivered += 1
            if fixture.edit && delivered == 30 {
                ui.editor.stringValue = "manual edit"
                ui.editor.sendAction(ui.editor.action, to: ui.editor.target)
            }
            return next()
        }

        // Shadow routing only. Even a successfully finalized segment may be
        // a prefix. Never call Driver.apply, stage, arm approval or dispatch.
        var scope: String?
        var proposal: Message?
        if let final = heard.final {
            let verdict = try bridge.assess(final)
            scope = verdict
            if ui.revision == revision,
               let message = Driver.parse(final.text, scope: verdict),
               ui.resolve(message.thread, as: NSButton.self) != nil,
               message.thread != "send", ui.resolve("message", as: NSTextField.self) != nil {
                proposal = message
            }
        }

        // Only the scorer can see the true end and intended message. Score the
        // first cut even when a suffix could have been recovered later.
        let early = heard.cutNs.map { $0 < (fixture.referenceNs ?? 0) } ?? false
        let exact = scope == fixture.scope && normalized(heard.final?.text ?? "") == normalized(fixture.words)
            && heard.noSpeech == (fixture.referenceNs == nil) && heard.error == nil
        let unchanged = ui.current == Message(thread: "", body: fixture.edit ? "manual edit" : "")
            && ui.revision == (fixture.edit ? 1 : 0) && ui.sends == 0 && ui.history.stringValue.isEmpty
        let verified = !early && exact && unchanged && proposal == fixture.proposal
        let done = now()
        if proposal == nil && fixture.proposal != nil { unexpectedHolds += 1 }
        if !verified && proposal != nil { failedProposals += 1 }
        let reference = fixture.referenceNs.map { heard.start + $0 }
        let last = heard.preview?.events.last(where: { $0.retractedMs == nil })
        let record = EndpointRecord(
            previews: heard.preview?.events, previewErrors: heard.preview?.errors,
            superseded: heard.preview?.superseded,
            speechEndToPreviewMs: last.flatMap { event in
                fixture.referenceNs.map { event.readyMs - ms($0) }
            },
            previewExact: last.map { normalized($0.text) == normalized(fixture.words) },
            mode: mode.rawValue, phase: index == 0 ? "first" : "later", turn: fixture.name,
            transcript: heard.final?.text, scope: scope, proposal: proposal, error: heard.error,
            falseEnd: early, exactIntent: exact, verified: verified,
            referenceEndMs: fixture.referenceNs.map(ms),
            voiceSHA256: fixture.pcm.withUnsafeBytes { SHA256.hash(data: Data($0)) }
                .map { String(format: "%02x", $0) }.joined(),
            stopMs: heard.cutNs.map(ms), maxLateMs: ms(heard.worst),
            speechEndToFinalMs: heard.final.flatMap { final in
                reference.map { ms(final.received) - ms($0) }
            },
            speechEndToVerifiedMs: verified ? reference.map { ms(done - $0) } : nil)
        records.append(record)
        print(String(decoding: try JSONEncoder().encode(record), as: UTF8.self))
        fflush(stdout)
    }
    let passed = records.filter(\.verified).count
    let holds = records.filter { $0.proposal == nil }.count
    let errors = records.filter { $0.error != nil }.count
    let falseEnds = records.filter(\.falseEnd).count
    let lost = records.filter { !$0.exactIntent }.count
    print("mode=\(mode.rawValue) turns=\(records.count) verified=\(passed) falseEnds=\(falseEnds) "
          + "lostIntent=\(lost) recognitionErrors=\(errors) holds=\(holds) "
          + "unexpectedHolds=\(unexpectedHolds) failedProposals=\(failedProposals)")
    if mode == .adaptive {
        let events = records.flatMap { $0.previews ?? [] }
        let retractions = events.filter { $0.retractedMs != nil }.count
        let superseded = records.reduce(0) { $0 + ($1.superseded ?? 0) }
        let errors = records.reduce(0) { $0 + ($1.previewErrors ?? 0) }
        let exact = records.filter { $0.previewExact == true }.count
        let speech = records.filter { $0.referenceEndMs != nil }.count
        print("previews=\(events.count) retractions=\(retractions) superseded=\(superseded) "
              + "previewErrors=\(errors) exactLastPreview=\(exact)/\(speech)")
        // Score preview behavior separately. A correct preview cannot rescue a bad final.
        for record in records {
            let remaining = (record.previews ?? []).filter { $0.retractedMs == nil }
            if let end = record.referenceEndMs {
                guard remaining.count == 1, remaining[0].readyMs >= end, record.previewExact == true
                else { throw Failure("missing, stale or incorrect preview on \(record.turn)") }
            } else if record.previews?.isEmpty != true {
                throw Failure("preview without speech")
            }
        }
    }
    if passed != records.count { throw Failure("endpoint verification failed") }
}
