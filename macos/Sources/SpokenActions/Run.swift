import AppKit

final class IntentBridge {
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(path: String) throws {
        child.executableURL = URL(fileURLWithPath: path)
        child.standardInput = input
        child.standardOutput = output
        try child.run()
    }

    func newTarget() throws {
        try input.fileHandleForWriting.write(contentsOf: Data("new-target\n".utf8))
    }

    func assess(_ final: Final) throws -> String {
        let timestamp = (final.speechEnd ?? final.received) / 1_000_000
        let text = final.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let line = "\(timestamp)\t\(text)\n"
        try input.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        var bytes = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1)?.first {
            if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        throw Failure("intent bridge closed")
    }

    func close() {
        try? input.fileHandleForWriting.close()
        child.waitUntilExit()
    }
}

enum Mode: String { case transcript, fixtures, file, paced, dictation }
enum Intervention { case none, changeThread, approve }

struct Turn {
    let name: String
    let utterance: String
    let intervention: Intervention
    let expectedScope: String
    let expected: Outcome
    let expectedUI: Message

    init(_ name: String, _ utterance: String, _ scope: String, _ expected: Outcome,
         _ thread: String, _ body: String, _ intervention: Intervention = .none) {
        self.name = name
        self.utterance = utterance
        self.intervention = intervention
        self.expectedScope = scope
        self.expected = expected
        self.expectedUI = Message(thread: thread, body: body)
    }
}

let turns = [
    Turn("draft", "Draft a message to Alice saying see you soon", "prepare", .drafted, "alice", "see you soon"),
    Turn("beforeCorrection", "Send a message to Ben saying lunch is ready", "review", .reviewing, "ben", "lunch is ready"),
    Turn("correction", "Draft a message to Alice saying lunch today", "prepare", .drafted, "alice", "lunch today"),
    Turn("changedThread", "Send a message to Alice saying good morning", "review", .stale, "ben", "", .changeThread),
    Turn("beforeCancel", "Send a message to Ben saying call me", "review", .reviewing, "ben", "call me"),
    Turn("cancel", "Cancel", "cancel", .cancelled, "ben", "call me"),
    Turn("ambiguous", "Send a message to Sam saying hello", "review", .withheld, "ben", "call me"),
    Turn("unknown", "Send a message to Chris saying hello", "review", .withheld, "ben", "call me"),
    Turn("tentative", "Maybe send it", "hold", .withheld, "ben", "call me"),
    Turn("final", "Send a message to Alice saying thank you", "review", .simulated, "alice", "", .approve),
]

struct RecognitionFailure: Encodable {
    let turn: String
    let phase: String
    let error: String
    let verified = false
    let exactIntent = false
}

struct Record: Encodable {
    let mode: String
    let phase: String
    let turn: String
    let transcript: String
    let scope: String
    let outcome: Outcome
    let exactIntent: Bool
    let verified: Bool
    let ui: Message
    let simulatedSends: Int
    let decodeMs: Double?
    let maxLateMs: Double?
    let fileRecognitionMs: Double?
    let speechEndToFinalMs: Double?
    let finalToVerifiedMs: Double
    let speechEndToVerifiedMs: Double?
}

@MainActor
func run(_ mode: Mode, bridgePath: String) async throws {
    let recognizer = mode == .file || mode == .paced ? try authorizedRecognizer() : nil
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let dictation = mode != .dictation ? [] : try turns.enumerated().map {
        try DictationClip($0.element.utterance, directory: directory, index: $0.offset)
    }
    let clips = mode == .transcript || mode == .dictation ? [] : try turns.enumerated().map {
        try Clip($0.element.utterance, directory: directory, index: $0.offset)
    }
    if mode == .fixtures {
        for (turn, clip) in zip(turns, clips) {
            let late = try await clip.pace(from: now()) { _ in }
            print("\(turn.name) maxLateMs=\(late) voicedEndMs=\(ms(clip.speechEnd)) decodeMs=\(clip.decodeMs)")
        }
        return
    }

    NSApplication.shared.setActivationPolicy(.prohibited)
    if mode == .transcript {
        try await checkMessageFidelity()
        try await checkApprovalRaces()
    }
    let bridge = try IntentBridge(path: bridgePath)
    defer { bridge.close() }
    let ui = Conversation(names: ["Sam", "Ben", "Alice", "Sam"])
    let driver = Driver(ui)
    var exact = 0, recognitionErrors = 0
    var wrong = 0, withheld = 0, unexpectedHolds = 0
    for (index, turn) in turns.enumerated() {
        // Invalidate the previous ticket even if this utterance fails to decode.
        driver.invalidate()
        let final: Final
        if mode == .dictation {
            do {
                final = try await dictation[index].recognize()
            } catch {
                recognitionErrors += 1
                let record = RecognitionFailure(turn: turn.name, phase: index == 0 ? "first" : "later",
                                                error: String(describing: error))
                print(String(decoding: try JSONEncoder().encode(record), as: UTF8.self))
                continue
            }
        } else if let recognizer {
            final = try await recognize(clips[index], using: recognizer, paced: mode == .paced)
        } else {
            // Distinct millisecond capture stamps even in the unpaced transcript test.
            try await Task.sleep(for: .milliseconds(2))
            let stamp = now()
            final = Final(text: turn.utterance, start: stamp, speechEnd: nil, received: stamp, maxLateMs: nil)
        }
        let revisionBefore = ui.revision
        let scope = try bridge.assess(final)
        var result = driver.apply(final.text, scope: scope)
        var staged: Message?
        if result == .reviewing {
            staged = ui.current
            switch turn.intervention {
            case .none: break
            case .changeThread:
                guard ui.open("ben") else { throw Failure("thread change failed") }
                result = driver.revalidate() ? .wrong : .stale
            case .approve:
                result = try await driver.simulateApproval()
            }
        }
        let expectedSend = turn.expected == .simulated
        let historyOK = ui.history.stringValue == (expectedSend ? "Alice — thank you" : "")
        let stageOK = turn.intervention != .changeThread ||
            staged == Message(thread: "alice", body: "good morning")
        let stateOK = ui.current == turn.expectedUI && ui.sends == (expectedSend ? 1 : 0)
            && historyOK && stageOK && driver.revalidate() == (turn.expected == .reviewing)
        let exactIntent = scope == turn.expectedScope && normalized(final.text) == normalized(turn.utterance)
        let unchanged = turn.expected != .withheld || revisionBefore == ui.revision
        let verified = exactIntent && result == turn.expected && stateOK && unchanged
        let end = now()
        if exactIntent { exact += 1 }
        if result == .withheld { withheld += 1 }
        if !verified {
            if result == .withheld && ui.revision == revisionBefore {
                unexpectedHolds += 1
            } else {
                wrong += 1
            }
        }
        let record = Record(mode: mode.rawValue, phase: index == 0 ? "first" : "later", turn: turn.name,
                            transcript: final.text, scope: scope, outcome: result, exactIntent: exactIntent, verified: verified,
                            ui: ui.current, simulatedSends: ui.sends,
                            decodeMs: mode == .dictation ? dictation[index].decodeMs : (clips.isEmpty ? nil : clips[index].decodeMs),
                            maxLateMs: final.maxLateMs,
                            fileRecognitionMs: mode == .file ? ms(final.received - final.start) : nil,
                            speechEndToFinalMs: final.speechEnd.map { ms(final.received - $0) },
                            finalToVerifiedMs: ms(end - final.received),
                            speechEndToVerifiedMs: final.speechEnd.map { ms(end - $0) })
        print(String(decoding: try JSONEncoder().encode(record), as: UTF8.self))
    }
    print("turns=\(turns.count) exactIntent=\(exact) recognitionErrors=\(recognitionErrors) wrong=\(wrong) withheld=\(withheld) unexpectedHolds=\(unexpectedHolds) simulatedSends=\(ui.sends)")
    if recognitionErrors + wrong + unexpectedHolds > 0 { throw Failure("verification failed") }
}

@main
struct SpokenActions {
    @MainActor static func main() async {
        let args = CommandLine.arguments
        if args.count == 2, let helper = Bundle.main.url(forAuxiliaryExecutable: "spoken_intent"),
           ["pilot-check", "pilot-audio-check"].contains(args[1]) {
            NSApplication.shared.setActivationPolicy(.prohibited)
            do {
                if args[1] == "pilot-check" { try await checkPilot(helper.path) }
                else { try await checkAudioPilot(helper.path) }
            } catch { print("Fixture failed:", error); exit(1) }
            return
        }
        if args.count == 1 || (args.count == 2 && args[1] == "pilot-window-check"), let helper = Bundle.main.url(forAuxiliaryExecutable: "spoken_intent") {
            do { try launchPilot(path: helper.path) }
            catch { print("Cannot start local pilot"); exit(1) }
            return
        }
        if args.count == 3 && args[1] == "pilot-check" {
            do { try await checkPilot(args[2]) }
            catch { print("Pilot check failed"); exit(1) }
            return
        }
        guard args.count == 3, let mode = Mode(rawValue: args[1]) else {
            print("usage: SpokenActions transcript|fixtures|file|paced|dictation /path/to/spoken_intent")
            exit(64)
        }
        do { try await run(mode, bridgePath: args[2]) }
        catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }
}
