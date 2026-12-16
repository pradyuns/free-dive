import AppKit
import AVFoundation
import FreeDiveMacCore
import Speech

@MainActor
final class Pilot: ObservableObject {
    private let bridge: PilotIntentBridge
    private let driver = Driver(Conversation(names: ["Alice", "Ben", "Sam", "Sam"]))
    @Published var command = ""
    @Published private(set) var target: PilotTarget = .home
    @Published private(set) var draft: ComposeDraft?
    @Published private(set) var awaitingRecipient: ComposeRecipientRequest?
    private var editing: DraftRevision?
    @Published private(set) var reviewID: UUID?
    private let handoff: ComposeHandoff
    @Published private(set) var guidance: VisualGuidance?
    @Published var phrase = ""
    @Published var automaticFinish = false
    @Published private(set) var shortcutEnabled = false
    weak var pilotWindow: NSWindow?
    private let shortcut = QuickShortcut()
    private var shortcutTurn: Int?
    private var returnFocus: (@MainActor () -> Void)?
    private static let shortcutPreference = "EnableFreeDiveHoldToSpeak"
    func restoreShortcutPreference() {
        if UserDefaults.standard.bool(forKey: Self.shortcutPreference) { setShortcut(true) }
    }
    private var endedAutomatically = false
    @Published private(set) var connection: DesktopState?
    @Published private(set) var watching = false
    @Published private(set) var changes = 0
    @Published private(set) var proposal = "" {
        didSet { proposalID = UUID() }
    }
    private(set) var proposalID = UUID()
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
    @Published private(set) var status = "Type a request or click Speak. Your microphone is off."
    @Published private(set) var busy = false
    @Published private(set) var startingHelper = false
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

    init(path: String, log: URL, handoff: ComposeHandoff = ComposeHandoff(), warmInBackground: Bool = false) throws {
        self.handoff = handoff
        self.log = log
        let fd = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("Cannot create log") }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if warmInBackground { bridge = PilotIntentBridge(starting: path) }
        else { bridge = try PilotIntentBridge(path: path) }
        record(.opened)
        if warmInBackground {
            startingHelper = true
            Task { [weak self, bridge] in
                let ready = await bridge.waitForStartup()
                guard let self, !Task.isCancelled else { return }
                startingHelper = false
                if !ready && turn == 0 {
                    status = "The local intent check couldn’t start. No actions can run until it recovers."
                    record(.bridgeFailed)
                }
            }
        }
    }

    private enum Event: String {
        case awaitingRecipient, recipientResolved, reviewInvalidated, editedDraft
        case shortcutPinned, shortcutUnbound, shortcutReturnRequested, proposalAccepted, shortcutStart, shortcutRelease, shortcutAbandoned, shortcutUnavailable, actionComplete
        case focusLost, editing, selectedTarget, draftReady, composerRequested, composerUnavailable, autoEndpoint, previewOnly, routed, clarified
        case visualSearch, visualMatch, visualAmbiguous, visualMiss, visualLost
        case createRequested, createVerified, createDenied, createShared, createUncertain
        case navigate, attached, detached, watchOn, watchOff, planStart, planReady, planFailed
        case actionStart, stepVerified, targetChanged, actionFailed, confirmedInsert, insertVerified
        case flagged, opened, closed, typed, permission, denied, unavailable, listening, released, recognized, failed, starting, inputFailed
        case stale, stopped, expired, approving, simulated, withheld, drafted, reviewing, cancelled
        case prepare, review, cancel, hold, mismatch, timedOut, bridgeFailed
    }

    private func record(_ event: Event, audioFault: Microphone.Fault? = nil, desktopFault: DesktopError? = nil) {
        guard logging else { return }
        var row: [String: Any] = ["v": 3, "target": target.rawValue, "seq": sequence, "turn": turn, "ms": ms(now()-start),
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

    var hasPendingWork: Bool {
        review || busy || draft != nil || awaitingRecipient != nil || editing != nil || !pendingText.isEmpty || !proposal.isEmpty
    }

    private var revision: DraftRevision? {
        if let editing { return editing }
        guard let insertUntil else { return nil }
        let request: LocalRequest
        if let draft { request = .compose(draft) }
        else if let awaitingRecipient { request = .recipient(awaitingRecipient) }
        else if reviewID != nil, !pendingText.isEmpty {
            request = createsNew ? .create(target, pendingText) : .insert(pendingText)
        } else { return nil }
        return DraftRevision(request: request, expires: insertUntil)
    }

    func replaceCommand(_ text: String) {
        // macOS can write the unchanged value back on field resignation.
        guard !text.utf8.elementsEqual(command.utf8) else { return }
        if editing == nil, hasPendingWork {
            record(.editing)
            if let prior = revision {
                record(.reviewInvalidated)
                invalidate()
                editing = prior
                expireReview(at: prior.expires)
                status = "Previous review cleared. Type “Change it to …” or start a new request."
            } else { stop() }
        }
        command = text
    }

    func resignFocus() {
        if watching { stopVisual() }
        // A permission sheet can steal focus before capture starts. During
        // creation the single request may already be inside the other app.
        guard !creating, (!checkingAccess || shortcutTurn != nil), hasPendingWork else { return }
        record(.focusLost)
        stop()
    }

    private func invalidate() {
        shortcutTurn = nil
        returnFocus = nil
        handoff.cancel()
        draft = nil
        awaitingRecipient = nil
        editing = nil
        reviewID = nil
        endedAutomatically = false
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
        // Cancel is terminal for this turn. A subsequent command gets a new
        // monitor epoch, never the previous turn's permission or cancellation.
        do { try bridge.newTarget() }
        catch { record(.bridgeFailed) }
    }

    func shutdown() {
        shortcut.stop()
        stopVisual()
        invalidate()
        record(.closed)
        try? file.close()
        bridge.close()
    }

    func submit() {
        guard !creating else { return }
        let prior = revision
        if prior != nil && editing == nil { record(.reviewInvalidated) }
        invalidate()
        record(.typed)
        let text = command
        command = ""
        accept(text, for: turn, prior: prior)
    }

    func accept(_ text: String, for token: Int, voice: Bool = false, reviewed: Bool = false,
                origin: ShortcutWindow? = nil, prior: DraftRevision? = nil) {
        guard token == turn else { record(.stale); return }
        deadline?.cancel()
        microphone = nil
        busy = false
        listening = false
        finalText = text
        guard LocalRequest.accepts(text)
        else { status = "Use one short request."; record(.withheld); return }
        let t = now()
        do {
            if origin != nil {
                // A global shortcut must never fall back to a previously attached
                // app, including a simulation or an old TextEdit document.
                stopVisual()
                connection = nil
                surface = nil
                target = .home
                try bridge.newTarget()
            }
            let correction = target != .sample && origin == nil ? DraftRevision.parse(text, prior: prior) : nil
            var request = correction ?? LocalRequest.parse(text, target: target, connected: connection != nil)
            if let origin, case .navigation(let explicit, let steps) = request {
                guard let kind = origin.kind, origin.surface != nil,
                      explicit == nil || explicit == kind else {
                    status = "No matching window at shortcut press. Connect the intended app to continue."
                    record(.shortcutUnbound)
                    return
                }
                request = .navigation(kind, steps)
            }
            if case .cancel = request {
                stop()
                return
            }
            if case .clarify(let hint) = request {
                status = hint
                record(.clarified)
                return
            }
            if correction != nil { record(.editedDraft) }
            if let destination = request.destination, target != destination {
                try bridge.newTarget()
                stopVisual()
                phrase = ""
                connection = nil
                surface = nil
                target = destination
                record(.routed)
            }
            let intent = request.assessment(text)
            let scope = try bridge.assess(Final(text: intent, start: t, speechEnd: nil, received: t, maxLateMs: nil))
            switch scope {
            case "navigate": record(.navigate)
            case "prepare": record(.prepare)
            case "review": record(.review)
            case "cancel": record(.cancel)
            default: record(.hold)
            }
            if target != .sample {
                if scope == "cancel" { stop(); return }
                switch request {
                case .create(_, let body) where scope == "prepare":
                    stage(body, new: true)
                case .insert(let body) where scope == "prepare" && target == .textEdit && connection?.emptyEditor != nil:
                    stage(body, new: false)
                case .compose(let draft) where scope == "prepare":
                    stageComposer(draft)
                case .recipient(let pending) where scope == "prepare":
                    awaitingRecipient = pending
                    expireReview(at: .now + .seconds(60))
                    status = "Enter the exact recipient. No Contacts lookup is used."
                    record(.awaitingRecipient)
                case .navigation(let kind, _) where scope == "navigate":
                    guard kind != nil else {
                        status = "Choose Safari or TextEdit, or name the app in your request."
                        record(.clarified)
                        return
                    }
                    if let origin, let selected = origin.surface, let kind {
                        busy = true
                        work = Task {
                            do {
                                let state = try await selected.inspect()
                                guard turn == token, !Task.isCancelled else { return }
                                attach(selected, state: state, kind: kind)
                                returnFocus = origin.restore
                                routeDesktop(intent, scope: scope, isVoice: true, reviewed: false)
                            } catch { failed(error, token) }
                        }
                    } else {
                        routeDesktop(intent, scope: scope, isVoice: voice, reviewed: reviewed)
                    }
                default:
                    status = "Held. Try a single, specific request. No action taken."
                    record(.withheld)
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
        } catch { status = "Local intent check unavailable. Nothing ran. Try again in a moment."; record(.bridgeFailed) }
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

    func setShortcut(_ enabled: Bool) {
        guard enabled != shortcutEnabled else { return }
        if !enabled {
            shortcut.stop()
            shortcutEnabled = false
            UserDefaults.standard.removeObject(forKey: Self.shortcutPreference)
            if shortcutTurn != nil { stop() }
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            status = "Use Speak once to allow microphone access before turning on the shortcut."
            record(.shortcutUnavailable)
            return
        }
        do {
            try shortcut.start(pressed: { [weak self] in self?.beginShortcut() },
                               released: { [weak self] in self?.endShortcut() })
            shortcutEnabled = true
            UserDefaults.standard.set(true, forKey: Self.shortcutPreference)
            status = "Hold Control–Option–Space and wait for Listening. Release to finish."
        } catch {
            shortcutEnabled = false
            status = "Shortcut unavailable. Another app may already use it."
            record(.shortcutUnavailable)
        }
    }

    private func beginShortcut() {
        guard shortcutEnabled, !busy, !startingHelper, !creating, pilotWindow != nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            setShortcut(false)
            status = "Microphone unavailable. The shortcut is off."
            record(.shortcutUnavailable)
            return
        }
        listen(shortcut: true, source: ShortcutWindow.frontmost())
    }

    func endShortcut() {
        guard shortcutTurn == turn else { return }
        shortcutTurn = nil
        if listening {
            record(.shortcutRelease)
            finish()
        } else if busy {
            stop()
            status = "Released before listening started. Hold until you see Listening."
            record(.shortcutAbandoned)
        }
    }

    // The fixture can feed timed packets through the same code as capture.
    // It is only supplied by the built-in test commands. No audio file path
    // or caller-provided transcript is accepted by the application.
    typealias Replay = @MainActor (Microphone) -> Void
    func listen(shortcut: Bool = false, source: ShortcutWindow? = nil, replay: Replay? = nil) {
        guard !creating else { return }
        let prior = source == nil ? revision : nil
        if revision != nil && editing == nil { record(.reviewInvalidated) }
        invalidate()
        busy = true
        finalText = ""
        command = ""
        let token = turn
        if shortcut { shortcutTurn = token; record(.shortcutStart) }
        checkingAccess = true
        status = "Checking on-device dictation…"
        record(.permission)
        work = Task { [weak self] in
            guard let self, turn == token else { return }
            var origin: ShortcutWindow?
            if shortcut {
                if let source {
                    do { origin = try await source.pinned() }
                    catch {
                        guard token == turn else { return }
                        stop()
                        status = "The active app changed. Hold the shortcut again."
                        return
                    }
                    guard token == turn, shortcutTurn == turn else { return }
                    record(origin?.surface != nil ? .shortcutPinned : .shortcutUnbound)
                }
                if replay == nil {
                    guard let window = pilotWindow else { stop(); return }
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                    NSApp.activate()
                }
            }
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
            let allowed: Bool
            if replay != nil { allowed = true }
            else if shortcut { allowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
            else { allowed = await AVCaptureDevice.requestAccess(for: .audio) }
            guard turn == token else { return }
            checkingAccess = false
            guard allowed else {
                busy = false
                status = "Microphone unavailable. Type a request instead."
                record(.denied)
                return
            }
            if shortcut && replay == nil {
                let end = ContinuousClock.now + .milliseconds(400)
                while (!NSApp.isActive || NSApp.keyWindow !== pilotWindow) && ContinuousClock.now < end {
                    do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                    guard turn == token, shortcutTurn == turn else { return }
                }
            }
            guard replay != nil || (NSApp.isActive && pilotWindow != nil && NSApp.keyWindow === pilotWindow) else {
                stop()
                status = "Click Speak again when this window is active."
                return
            }
            startingMic = true
            status = "Starting microphone… Wait for Listening."
            record(.starting)
            timeout(token, seconds: 8)
            let endpoint: (@MainActor @Sendable () -> Void)?
            if automaticFinish && !shortcut {
                endpoint = { [weak self] in self?.finishIfCurrent(token) }
            } else { endpoint = nil }
            let mic = Microphone(onEndpoint: endpoint)
            microphone = mic
            var opening = true
            do {
                if replay == nil { try await mic.start() }
                opening = false
                guard turn == token else { mic.cancel(); return }
                startingMic = false
                listening = true
                record(.listening)
                status = shortcut ? "Listening on this Mac. Release the shortcut to finish." :
                    endpoint == nil ? "Listening on this Mac. Click Finish after speaking." :
                    "Listening. Pause to finish or click Finish now."
                timeout(token, seconds: 18)
                replay?(mic)
                let text = try await mic.recognize()
                guard token == turn else { mic.cancel(); return }
                guard !listening else { throw Failure("Recognition ended before Finish") }
                record(.recognized)
                accept(text, for: token, voice: true, origin: origin, prior: prior)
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

    func finishIfCurrent(_ token: Int) {
        guard token == turn, listening, automaticFinish else { return }
        endedAutomatically = true
        record(.autoEndpoint)
        finish()
    }

    func finish() {
        guard listening else { return }
        shortcutTurn = nil
        listening = false
        status = "Finishing local dictation…"
        record(.released)
        timeout(turn, seconds: 8)
        microphone?.finish()
    }
}

extension Pilot {
    @discardableResult
    func choose(_ destination: PilotTarget) -> Bool {
        if hasPendingWork { record(.selectedTarget) }
        stopVisual()
        invalidate()
        surface = nil
        connection = nil
        do { try bridge.newTarget() }
        catch { status = "Local intent check unavailable. Nothing ran. Try again in a moment."; record(.bridgeFailed); return false }
        target = destination
        phrase = ""
        finalText = ""
        command = ""
        status = switch destination {
        case .home: "What would you like to do?"
        case .notes: "Ready to draft a new note."
        case .textEdit: "Create a document or connect an existing window."
        case .safari: "Open the intended Safari window, then click Connect."
        case .compose: "Use an email address or international phone number. You control Send."
        case .sample: "Simulation only."
        }
        record(.detached)
        return true
    }

    func connect() {
        let kind = target
        guard kind.hasWindow, !busy, !creating else { return }
        // Only a local, unbound request can survive its first connection.
        // Never transfer a previously reviewed or cloud plan to another window.
        let prior = connection == nil && surface == nil ? proposal : ""
        guard choose(kind) else { return }
        guard AXIsProcessTrusted() else { failed(DesktopError.permission, turn); return }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundle)
        guard apps.count == 1, let app = apps.first else { failed(DesktopError.window, turn); return }
        let selected = MacSurface(pid: app.processIdentifier, kind: kind)
        busy = true
        let token = turn
        work = Task {
            do {
                #if FD_LIVE_FIXTURES
                if let file = LiveTrial.current?.speechFile { await selected.restrict(to: file) }
                #endif
                let state = try await selected.connect()
                guard token == turn else { return }
                attach(selected, state: state, kind: kind)
                proposal = prior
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
        guidance = nil
        changes = 0
    }

    func toggleVisual() {
        if watching { stopVisual(); return }
        guard let mac = surface as? MacSurface, let baseline = connection, target == .textEdit else { return }
        watchGeneration += 1
        let generation = watchGeneration
        let query = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty || (LocalRequest.accepts(query) && query.utf8.count <= 120) else {
            status = "Use a single short phrase."
            return
        }
        watching = true
        if !query.isEmpty { guidance = .checking; record(.visualSearch) }
        record(.watchOn)
        visualWork = Task {
            do {
                let id = try await mac.visualID()
                try Task.checkCancellation()
                try await visual.start(pid: mac.pid, windowID: id, phrase: query, onGuidance: { [weak self] value in
                    guard let self, generation == watchGeneration, watching, guidance != value else { return }
                    guidance = value
                    switch value {
                    case .found: record(.visualMatch)
                    case .ambiguous: record(.visualAmbiguous)
                    case .missing: record(.visualMiss)
                    case .checking: break
                    }
                }, validate: {
                    await mac.matchesVisualScope(baseline, windowID: id)
                }) { [weak self] changed in
                    guard let self, generation == watchGeneration else { return }
                    if changed { changes += 1 }
                    else { record(.visualLost); stopVisual(); status = "Window observation stopped. Check scope and Screen Recording permission." }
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

    private func routeDesktop(_ text: String, scope: String, isVoice: Bool, reviewed: Bool) {
        guard surface != nil, connection != nil else {
            if scope == "navigate", DesktopStep.parse(text) != nil {
                proposal = text
                status = "Connect the intended window to review these steps."
                record(.previewOnly)
            } else {
                status = "Connect a compatible window or create a new document."
                record(.withheld)
            }
            return
        }
        if scope == "cancel" || ["stop", "cancel"].contains(text.lowercased()) { stop(); return }
        if scope == "navigate", let steps = DesktopStep.parse(text) {
            // Spoken "tap" has previously decoded as "tab". Require a separate choice.
            if isVoice && (endedAutomatically || steps.contains(where: \.tab)) {
                proposal = steps.map(\.rawValue).joined(separator: " then ")
                status = "Check the spoken steps before running them."
                record(.previewOnly)
                return
            }
            execute(steps, reviewed: reviewed)
            return
        }
        status = "Held. Try a listed command or request a navigation suggestion."
        record(.withheld)
    }

    private func expireReview(at until: ContinuousClock.Instant) {
        deadline?.cancel()
        let token = turn
        insertUntil = until
        deadline = Task { [weak self] in
            do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
            guard let self, turn == token, insertUntil == until else { return }
            expireInsert()
        }
    }

    func resolveRecipient(_ id: UUID, literal: String) {
        guard let pending = awaitingRecipient, pending.id == id, !busy, !creating, target == .compose else { return }
        guard let insertUntil, .now < insertUntil else { expireInsert(); return }
        guard let draft = pending.resolving(literal) else {
            status = pending.channel == .email ? "Enter one complete email address." : "Enter one international number starting with +."
            return
        }
        awaitingRecipient = nil
        record(.recipientResolved)
        stageComposer(draft)
    }

    private func stageComposer(_ value: ComposeDraft) {
        handoff.prepare(value)
        draft = value
        expireReview(at: .now + .seconds(60))
        status = "Check the recipient and text. Opening a draft never presses Send."
        record(.draftReady)
    }

    func editRequest() {
        let text = revision?.editableText ?? finalText
        stop()
        command = text
        status = "Edit the request, then choose Run to review again."
    }

    func openComposer(_ id: UUID) {
        guard let current = draft, current.id == id, !busy, !creating else { return }
        guard let insertUntil, ContinuousClock.now < insertUntil else { expireInsert(); return }
        deadline?.cancel()
        draft = nil
        self.insertUntil = nil
        let token = turn
        let result = handoff.open(id)
        guard token == turn else { return }
        switch result {
        case .requested:
            status = "Requested an unsent draft. Check the recipient and text in the other app before sending."
            record(.composerRequested)
        case .unavailable, .stale:
            status = "Composer unavailable. Check the app and its account settings."
            record(.composerUnavailable)
        }
    }

    private func stage(_ body: String, new: Bool) {
        reviewID = UUID()
        createsNew = new
        pendingText = body
        expireReview(at: .now + .seconds(30))
        status = new ? "Review the text before creating it in \(target.rawValue)." : "Check the draft before inserting it into the empty TextEdit window."
        record(.drafted)
    }

    private func expireInsert() {
        invalidate()
        status = "Review expired. Repeat the request to try again."
        record(.expired)
    }

    func insertDraft(_ id: UUID) {
        guard id == reviewID, !pendingText.isEmpty, !busy, !creating else { return }
        reviewID = nil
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

    private func execute(_ steps: [DesktopStep], reviewed: Bool) {
        guard let surface, let before = connection else { return }
        let token = turn
        busy = true
        record(.actionStart)
        work = Task {
            do {
                // Direct commands are relative to the current view. The surface
                // pins its process and main AX window across inspections. A plan
                // shown for review remains bound to the exact reviewed state.
                let start = try await surface.inspect()
                try Task.checkCancellation()
                guard token == turn, start.windowIdentity == before.windowIdentity,
                      start == before || (!reviewed && before.windowIdentity != nil)
                else { throw DesktopError.changed }
                let after = try await DesktopPlan.execute(steps, on: surface, starting: start) { [weak self] count in
                    guard let self, token == self.turn else { return }
                    self.status = "Verified \(count) of \(steps.count) steps."
                    self.record(.stepVerified)
                }
                guard token == turn else { return }
                connection = after
                busy = false
                record(.actionComplete)
                if let restore = returnFocus {
                    returnFocus = nil
                    record(.shortcutReturnRequested)
                    restore()
                }
            } catch { failed(error, token) }
        }
    }

    func useProposal(_ id: UUID) {
        guard id == proposalID, !busy, !creating, connection != nil, surface != nil,
              DesktopStep.parse(proposal) != nil else { return }
        let steps = proposal
        let restore = returnFocus
        invalidate()
        returnFocus = restore
        command = ""
        record(.proposalAccepted)
        accept(steps, for: turn, reviewed: true)
    }

    typealias Planner = @Sendable (String, String, String) async throws -> [String]

    func suggest(_ text: String, apiModel: String, key: String,
                 planner: @escaping Planner = PilotPlanner.plan(request:model:key:)) {
        guard !text.isEmpty, text.utf8.count <= 1024, target.hasWindow, connection != nil, !key.isEmpty, !busy, !creating else { return }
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
