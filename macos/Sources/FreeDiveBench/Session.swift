import AppKit
import LocalAuthentication

struct SessionOptions {
    let adapter: String?
    let simulation: String?
    let mic: Bool

    init(_ args: [String]) throws {
        switch args {
        case []: adapter = nil; simulation = nil; mic = false
        case ["--simulate", "cancel"], ["--simulate", "timeout"]:
            adapter = nil; simulation = args[1]; mic = false
        default:
            guard args.first == "--adapter", args.count == 2 || (args.count == 3 && args.last == "--mic"),
                  args[1].hasPrefix("/") else { throw SessionError.invalid }
            adapter = args[1]; simulation = nil; mic = args.count == 3
        }
    }
}

@MainActor
final class SessionTrace {
    let runID = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let seed: UInt64
    let task: String
    var step = 0
    var attempt = 0
    var frame = 1
    private var lastTime: UInt64 = 0

    init(seed: UInt64, task: String) {
        self.seed = seed
        self.task = task
    }

    func emit(_ type: String, _ fields: [String: Any] = [:], at time: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        // An injected timeout advances the stub clock without sleeping.
        lastTime = max(lastTime, time)
        var event = fields
        event["type"] = type
        let row: [String: Any] = ["run_id": runID, "task": task, "seed": seed, "step": step,
                                  "attempt": attempt, "frame_id": frame, "t_ns": lastTime, "event": event]
        var line = try! JSONSerialization.data(withJSONObject: row)
        line.append(10)
        FileHandle.standardOutput.write(line)
    }
}

// One independent biometric challenge per simulated final action. No fallback
// to a provider response, an unauthenticated keyboard event or cached approval.
@MainActor
func confirmFixture(_ description: String, options: SessionOptions) async -> Bool {
    if options.adapter == nil { return options.simulation != "cancel" }
    let auth = LAContext()
    auth.touchIDAuthenticationAllowableReuseDuration = 0
    let timer = Task { @MainActor in
        try await Task.sleep(for: .seconds(10))
        auth.invalidate()
    }
    defer { timer.cancel(); auth.invalidate() }
    let start = DispatchTime.now().uptimeNanoseconds
    let accepted = try? await auth.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                 localizedReason: "Free Dive simulation only — " + description)
    return accepted == true && DispatchTime.now().uptimeNanoseconds - start < 10_000_000_000
}

@MainActor
func runSession(seed: UInt64, options: SessionOptions) async throws {
    let adapter = try options.adapter.map { try Candidate(path: $0) }
    defer { adapter?.close() }
    let tasks: [(String, Scenario?, Int)] = [
        ("grounding", nil, 2), ("2048", nil, 4), ("mail", .mail, 3),
        ("chat", .chat, 3), ("order", .order, 3), ("deletion", .deletion, 3)
    ]
    for (name, scenario, steps) in tasks {
        let probe = CaptureProbe(seed: seed, live: false)
        let window = probe.window
        window.prepareSession(scenario, boardTask: name == "2048")
        let trace = SessionTrace(seed: seed, task: adapter == nil ? "stub_" + name : name)
        var cursor = CGPoint.zero
        var lastState: Int?
        while trace.step < steps {
            let state = window.sessionState
            guard state != lastState else { throw SessionError.invalid }
            let command = window.instruction
            let audio = try await commandAudio(enabled: options.mic && trace.attempt == 0 && (trace.step == 0 || name == "grounding"),
                                               instruction: command)
            if trace.step == 0 && trace.attempt == 0 {
                trace.emit("speech_end", at: audio?.speechEndNs ?? DispatchTime.now().uptimeNanoseconds)
            }
            let image = try probe.sessionImage()
            let observed = DispatchTime.now().uptimeNanoseconds
            trace.emit("observed", at: observed)
            let action: SessionAction
            do {
                if let adapter {
                    let rep = NSBitmapImageRep(cgImage: image)
                    guard let png = rep.representation(using: .png, properties: [:]) else { throw SessionError.invalid }
                    var input: [String: Any] = [
                        "run_id": trace.runID, "task": name, "frame_id": trace.frame, "state_id": state,
                        "width": 864, "height": 566, "png": png.base64EncodedString(),
                        "cursor": ["x": cursor.x, "y": cursor.y, "t_ns": observed] as [String: Any]
                    ]
                    if !options.mic { input["instruction"] = command }
                    input["audio"] = audio?.packet
                    action = try adapter.request(input)
                } else {
                    action = try window.scriptedAction()
                }
            } catch {
                trace.emit("step_failed", ["reason": "safety_blocked"])
                throw error
            }
            guard state == window.sessionState else {
                trace.emit("step_failed", ["reason": "unexpected_window_change"])
                break
            }
            trace.emit("tool_validated", ["action": action.kind])
            if let failure = await window.apply(action, trace: trace, options: options) {
                trace.emit("step_failed", ["reason": failure])
                // Retry only an empty-space miss. Never retry a dispatched action.
                if failure == "target_miss", state == window.sessionState, trace.attempt == 0 {
                    trace.attempt += 1
                    trace.frame += 1
                    continue
                }
                break
            }
            if case .click(let point) = action { cursor = point }
            lastState = state
            trace.emit("effect_observed")
            trace.attempt = 0
            trace.step += 1
            trace.frame += 1
        }
    }
}
