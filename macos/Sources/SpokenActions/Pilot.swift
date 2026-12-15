import AppKit
import AVFoundation
import FreeDiveMacCore
import Speech

@MainActor
final class Pilot: ObservableObject {
    private let bridge: IntentBridge
    private let driver = Driver(Conversation(names: ["Alice", "Ben", "Sam", "Sam"]))
    @Published var command = ""
    @Published private(set) var message = Message(thread: "", body: "")
    @Published private(set) var sent: Message?
    @Published private(set) var review = false
    @Published private(set) var status = "Try a sample request or type your own."
    @Published private(set) var busy = false
    @Published private(set) var startingMic = false
    @Published private(set) var listening = false
    @Published private(set) var checkingAccess = false
    @Published private(set) var logging = true
    @Published private(set) var marked = false
    @Published private(set) var finalText = ""
    private(set) var turn = 0
    var sendCount: Int { driver.ui.sends }
    private var work: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var microphone: Microphone?
    private let file: FileHandle
    let log: URL
    private let start = now()
    private var sequence = 0

    init(path: String, log: URL) throws {
        self.log = log
        let fd = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("Cannot create log") }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        bridge = try IntentBridge(path: path)
        record(.opened)
    }

    private enum Event: String {
        case flagged, opened, closed, typed, permission, denied, unavailable, listening, released, recognized, failed, starting, inputFailed
        case stale, stopped, expired, approving, simulated, withheld, drafted, reviewing, cancelled
        case prepare, review, cancel, hold, mismatch, timedOut, bridgeFailed
    }

    private func record(_ event: Event, audioFault: Microphone.Fault? = nil) {
        guard logging else { return }
        var row: [String: Any] = ["v": 2, "seq": sequence, "turn": turn, "ms": ms(now()-start),
            "event": event.rawValue, "revision": driver.ui.revision, "simulatedSends": sendCount]
        if let audioFault { row["audioFault"] = audioFault.rawValue }
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
            data.append(10)
            try file.write(contentsOf: data)
            sequence += 1
        } catch { logging = false }
    }

    func markIssue() {
        guard logging, !marked else { return }
        record(.flagged)
        marked = logging
    }

    private func invalidate() {
        startingMic = false
        marked = false
        checkingAccess = false
        turn += 1
        driver.invalidate()
        work?.cancel()
        deadline?.cancel()
        microphone?.cancel()
        microphone = nil
        work = nil
        deadline = nil
        review = false
        listening = false
        busy = false
    }

    func stop() {
        invalidate()
        status = "Stopped. No pending approval."
        record(.stopped)
    }

    func shutdown() {
        invalidate()
        record(.closed)
        try? file.close()
        bridge.close()
    }

    func submit() {
        invalidate()
        record(.typed)
        let text = command
        command = ""
        accept(text, for: turn)
    }

    func accept(_ text: String, for token: Int) {
        guard token == turn else { record(.stale); return }
        deadline?.cancel()
        microphone = nil
        busy = false
        listening = false
        finalText = text
        guard !text.isEmpty, text.utf8.count <= 1024,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.illegalCharacters.contains($0) })
        else { status = "Use one short request."; record(.withheld); return }
        let t = now()
        do {
            let scope = try bridge.assess(Final(text: text, start: t, speechEnd: nil, received: t, maxLateMs: nil))
            switch scope {
            case "prepare": record(.prepare)
            case "review": record(.review)
            case "cancel": record(.cancel)
            default: record(.hold)
            }
            let result = driver.apply(text, scope: scope)
            message = driver.ui.current
            switch result {
            case .drafted:
                status = "Draft ready. Nothing sent."
                record(.drafted)
            case .reviewing:
                review = driver.revalidate()
                guard review else { status = "Review unavailable."; record(.mismatch); return }
                status = "Check the recipient and message. Review expires in 5 seconds."
                record(.reviewing)
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self, turn == token else { return }
                    invalidate()
                    status = "Review expired. Repeat the request to try again."
                    record(.expired)
                }
            case .cancelled: status = "Cancelled."; record(.cancelled)
            default:
                status = "Held. Try the sample wording with Alice or Ben."
                record(.withheld)
            }
        } catch { status = "Local intent check failed. Restart the app."; record(.bridgeFailed) }
    }

    func approve() {
        guard review, !busy else { return }
        review = false
        busy = true
        record(.approving)
        let token = turn, expected = message, count = sendCount
        work = Task { [weak self] in
            guard let self, turn == token else { return }
            let result = try? await driver.simulateApproval()
            guard turn == token else { return }
            deadline?.cancel()
            busy = false
            message = driver.ui.current
            guard result == .simulated, sendCount == count + 1, message.body.isEmpty,
                  message.thread == expected.thread,
                  driver.ui.history.stringValue == "\(driver.ui.header.stringValue) — \(expected.body)" else {
                status = "Couldn’t verify. Check the draft."
                record(.mismatch)
                return
            }
            sent = expected
            status = "Simulation complete. No external delivery."
            record(.simulated)
        }
    }

    func listen() {
        invalidate()
        busy = true
        finalText = ""
        command = ""
        let token = turn
        checkingAccess = true
        status = "Checking on-device dictation…"
        record(.permission)
        work = Task { [weak self] in
            guard let self, turn == token else { return }
            var installed = false
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                installed = await DictationTranscriber.installedLocales.contains { $0.identifier(.bcp47) == "en-US" }
            }
            #endif
            guard token == turn else { return }
            guard installed else {
                invalidate()
                status = "US English dictation unavailable. Type a request instead."
                record(.unavailable)
                return
            }
            status = "Checking microphone access…"
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard turn == token else { return }
            checkingAccess = false
            guard allowed else {
                busy = false
                status = "Microphone unavailable. Type a request instead."
                record(.denied)
                return
            }
            guard NSApp.keyWindow != nil else {
                stop()
                status = "Click Speak again when this window is active."
                return
            }
            startingMic = true
            status = "Starting microphone… Wait for Listening."
            record(.starting)
            timeout(token, seconds: 8)
            let mic = Microphone()
            microphone = mic
            var opening = true
            do {
                try await mic.start()
                opening = false
                guard turn == token else { mic.cancel(); return }
                startingMic = false
                listening = true
                record(.listening)
                status = "Listening on this Mac. Click Finish after speaking."
                timeout(token, seconds: 18)
                let text = try await mic.recognize()
                guard token == turn else { mic.cancel(); return }
                guard !listening else { throw Failure("Recognition ended before Finish") }
                record(.recognized)
                accept(text, for: token)
            } catch {
                guard turn == token else { return }
                mic.cancel()
                let fault = await mic.failureReason()
                guard turn == token else { return }
                invalidate()
                if opening {
                    record(.inputFailed)
                    status = "Couldn’t start the microphone. Try typing instead."
                    return
                }
                switch fault {
                case .gap, .clock: status = "Audio timing jumped. Try again or change your input device."
                case .format, .copy: status = "Couldn’t read the microphone format. Try a different input."
                case .noAudio: status = "No audio received. Wait for Listening before speaking."
                case .limit, .overflow, .packet: status = "Audio interrupted. Try a shorter request."
                case nil: status = "Local dictation failed. Try again or type instead."
                }
                record(.failed, audioFault: fault)
            }
        }
    }

    private func timeout(_ token: Int, seconds: Int) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, turn == token else { return }
            invalidate()
            status = "Timed out. Nothing submitted."
            record(.timedOut)
        }
    }

    func finish() {
        guard listening else { return }
        listening = false
        status = "Finishing local dictation…"
        record(.released)
        timeout(turn, seconds: 8)
        microphone?.finish()
    }
}
