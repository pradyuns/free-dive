import AppKit
import AVFoundation
import FreeDiveMacCore
import Speech

@MainActor
final class Pilot: ObservableObject {
    private let bridge: IntentBridge
    private let driver = Driver(Conversation(names: ["Alice", "Ben", "Sam", "Sam"]))
    @Published var command = ""
    @Published private(set) var target: PilotTarget = .sample
    @Published private(set) var connection: DesktopState?
    @Published private(set) var watching = false
    @Published private(set) var changes = 0
    @Published private(set) var proposal = ""
    @Published private(set) var pendingText = ""
    @Published private(set) var remote = false
    private var surface: (any DesktopSurface)?
    private let visual = PilotVisual()
    private var watchGeneration = 0
    private var visualWork: Task<Void, Never>?
    @Published private(set) var createsNew = false
    @Published private(set) var creating = false
    var createDocument: (PilotTarget, String) async -> NewDocument.Outcome = NewDocument.create
    private var insertUntil: ContinuousClock.Instant?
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
        case createRequested, createVerified, createDenied, createShared, createUncertain
        case navigate, attached, detached, watchOn, watchOff, planStart, planReady, planFailed
        case actionStart, stepVerified, targetChanged, actionFailed, confirmedInsert, insertVerified
        case flagged, opened, closed, typed, permission, denied, unavailable, listening, released, recognized, failed, starting, inputFailed
        case stale, stopped, expired, approving, simulated, withheld, drafted, reviewing, cancelled
        case prepare, review, cancel, hold, mismatch, timedOut, bridgeFailed
    }

    private func record(_ event: Event, audioFault: Microphone.Fault? = nil, desktopFault: DesktopError? = nil) {
        guard logging else { return }
        var row: [String: Any] = ["v": 2, "seq": sequence, "turn": turn, "ms": ms(now()-start),
            "event": event.rawValue, "revision": driver.ui.revision, "simulatedSends": sendCount]
        if let desktopFault { row["desktopFault"] = String(describing: desktopFault) }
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
        proposal = ""
        pendingText = ""
        remote = false
        createsNew = false
        insertUntil = nil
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
        stopVisual()
        invalidate()
        status = creating ? "Creation may already be underway. Check the destination." : "Stopped. No pending approval."
        record(.stopped)
    }

    func shutdown() {
        stopVisual()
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

    func accept(_ text: String, for token: Int, voice: Bool = false) {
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
            let newBody = NewDocument.body(text, target: target, connected: connection != nil)
            let intent = newBody.map { "draft text " + $0 } ?? text
            let scope = try bridge.assess(Final(text: intent, start: t, speechEnd: nil, received: t, maxLateMs: nil))
            switch scope {
            case "navigate": record(.navigate)
            case "prepare": record(.prepare)
            case "review": record(.review)
            case "cancel": record(.cancel)
            default: record(.hold)
            }
            if target != .sample {
                if let newBody, scope == "prepare" {
                    stage(newBody, new: true)
                } else {
                    routeDesktop(text, scope: scope, isVoice: voice)
                }
                return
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
                accept(text, for: token, voice: true)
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

extension Pilot {
    func choose(_ destination: PilotTarget) {
        stop()
        surface = nil
        connection = nil
        do { try bridge.newTarget() }
        catch { status = "Local intent check failed. Restart the app."; return }
        target = destination
        finalText = ""
        command = ""
        status = destination == .notes ? "Ready to draft a new note." : destination == .textEdit ? "Draft a new document or connect an existing window." : destination == .sample ? "Simulation only." : "Open the intended window, then click Connect."
        record(.detached)
    }

    func connect() {
        let kind = target
        choose(kind)
        guard kind != .sample, AXIsProcessTrusted() else { failed(DesktopError.permission, turn); return }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundle)
        guard apps.count == 1, let app = apps.first else { failed(DesktopError.window, turn); return }
        let selected = MacSurface(pid: app.processIdentifier, kind: kind)
        busy = true
        let token = turn
        work = Task {
            do {
                let state = try await selected.connect()
                guard token == turn else { return }
                attach(selected, state: state, kind: kind)
            } catch { failed(error, token) }
        }
    }

    func attach(_ selected: any DesktopSurface, state: DesktopState, kind: PilotTarget) {
        surface = selected
        connection = state
        target = kind
        busy = false
        status = "Connected to \(kind.rawValue). Run acts on this window."
        record(.attached)
    }

    func stopVisual() {
        watchGeneration += 1
        visualWork?.cancel()
        visualWork = nil
        visual.stop()
        if watching { record(.watchOff) }
        watching = false
        changes = 0
    }

    func toggleVisual() {
        if watching { stopVisual(); return }
        guard let mac = surface as? MacSurface, let baseline = connection, target == .textEdit else { return }
        watchGeneration += 1
        let generation = watchGeneration
        watching = true
        record(.watchOn)
        visualWork = Task {
            do {
                let id = try await mac.visualID()
                try Task.checkCancellation()
                try await visual.start(pid: mac.pid, windowID: id, validate: {
                    guard let fresh = try? await mac.inspect() else { return false }
                    return fresh.document == baseline.document && fresh.selection == baseline.selection
                }) { [weak self] changed in
                    guard let self, generation == watchGeneration else { return }
                    if changed { changes += 1 }
                    else { stopVisual(); status = "Window observation stopped. Check scope and Screen Recording permission." }
                }
                try await Task.sleep(for: .seconds(30))
                guard generation == watchGeneration, !Task.isCancelled else { return }
                stopVisual()
            } catch {
                guard generation == watchGeneration, !Task.isCancelled else { return }
                stopVisual()
                status = "Couldn’t watch this window. Check Screen Recording permission."
            }
        }
    }

    private func failed(_ error: Error, _ token: Int) {
        guard token == turn else { return }
        stopVisual()
        busy = false
        let reason = error as? DesktopError ?? .unverified
        status = reason.rawValue
        if [.window, .changed, .unverified, .permission].contains(reason) {
            surface = nil
            connection = nil
            record(.targetChanged)
        }
        record(.actionFailed, desktopFault: reason)
    }

    private func routeDesktop(_ text: String, scope: String, isVoice: Bool) {
        guard surface != nil, connection != nil else { status = "Connect a window first."; return }
        if scope == "cancel" || ["stop", "cancel"].contains(text.lowercased()) { stop(); return }
        if scope == "navigate", let steps = DesktopStep.parse(text) {
            // Spoken "tap" has previously decoded as "tab". Require a separate choice.
            if isVoice && steps.contains(where: \.tab) {
                proposal = steps.map(\.rawValue).joined(separator: " then ")
                status = "Check the tab request before running it."
                return
            }
            execute(steps)
            return
        }
        if target == .textEdit, scope == "prepare", text.lowercased().hasPrefix("draft text "),
           connection?.emptyEditor != nil {
            let body = String(text.dropFirst("draft text ".count))
            if !body.trimmingCharacters(in: .whitespaces).isEmpty {
                stage(body, new: false)
                return
            }
        }
        status = "Held. Try a listed command or request a navigation suggestion."
        record(.withheld)
    }

    private func stage(_ body: String, new: Bool) {
        createsNew = new
        pendingText = body
        let token = turn
        let until = ContinuousClock.now + .seconds(30)
        insertUntil = until
        deadline = Task { [weak self] in
            do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
            guard let self, token == turn, insertUntil == until else { return }
            expireInsert()
        }
        status = new ? "Review the text before creating it in \(target.rawValue)." : "Check the draft before inserting it into the empty TextEdit window."
        record(.drafted)
    }

    private func expireInsert() {
        invalidate()
        status = "Insert expired. Repeat the request to try again."
        record(.expired)
    }

    func insertDraft() {
        guard !pendingText.isEmpty, !busy, !creating else { return }
        guard let insertUntil, ContinuousClock.now < insertUntil else { expireInsert(); return }
        deadline?.cancel()
        self.insertUntil = nil
        let text = pendingText
        pendingText = ""
        stopVisual()
        busy = true
        let token = turn
        if createsNew {
            createsNew = false
            creating = true
            let destination = target
            surface = nil
            connection = nil
            record(.createRequested)
            status = "Creating in \(destination.rawValue)… Check for a macOS Automation prompt."
            work = Task {
                guard token == turn else { creating = false; return }
                let result = await createDocument(destination, text)
                creating = false
                guard token == turn else { return }
                busy = false
                switch result {
                case .verified:
                    status = "Created and verified in \(destination.rawValue)."
                    record(.createVerified)
                case .denied:
                    status = "Check Free Dive’s Automation access in Privacy & Security."
                    record(.createDenied)
                case .shared:
                    status = "The default folder is shared. Nothing created."
                    record(.createShared)
                case .uncertain:
                    status = "Couldn’t verify creation. Check \(destination.rawValue) before retrying."
                    record(.createUncertain)
                }
            }
            return
        }
        guard let surface, let before = connection else { busy = false; return }
        record(.confirmedInsert)
        work = Task {
            do {
                try await surface.write(text, before: before)
                guard token == turn else { return }
                busy = false
                status = "Verified the text in TextEdit. Reconnect for the next command."
                self.surface = nil
                connection = nil
                record(.insertVerified)
            } catch {
                failed(error, token)
                if token == turn && error as? DesktopError == .unverified {
                    status = "Text may already be inserted. Check TextEdit before retrying."
                }
            }
        }
    }

    private func execute(_ steps: [DesktopStep]) {
        guard let surface, let before = connection else { return }
        let token = turn
        busy = true
        record(.actionStart)
        work = Task {
            do {
                let after = try await DesktopPlan.execute(steps, on: surface, starting: before) { [weak self] count in
                    guard let self, token == self.turn else { return }
                    self.status = "Verified \(count) of \(steps.count) steps."
                    self.record(.stepVerified)
                }
                guard token == turn else { return }
                connection = after
                busy = false
            } catch { failed(error, token) }
        }
    }

    func useProposal() {
        guard !proposal.isEmpty, !busy else { return }
        command = proposal
        submit()
    }

    typealias Planner = @Sendable (String, String, String) async throws -> [String]

    func suggest(_ text: String, apiModel: String, key: String,
                 planner: @escaping Planner = PilotPlanner.plan(request:model:key:)) {
        guard !text.isEmpty, text.utf8.count <= 1024, target != .sample, !key.isEmpty, !busy else { return }
        invalidate()
        let token = turn
        finalText = text
        remote = true
        status = "Preparing a suggestion. No actions will run."
        record(.planStart)
        busy = true
        work = Task {
            do {
                let actions = try await planner(text, apiModel, key)
                guard turn == token else { return }
                proposal = actions.joined(separator: " then ")
                busy = false
                remote = false
                status = proposal.isEmpty ? "No API suggestion." : "Check the proposed steps before running."
                record(.planReady)
            } catch {
                guard turn == token else { return }
                remote = false
                busy = false
                status = "Couldn’t obtain a plan. No action taken."
                record(.planFailed)
            }
        }
    }
}
