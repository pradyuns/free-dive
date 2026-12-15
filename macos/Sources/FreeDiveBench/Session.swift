import AppKit
import LocalAuthentication

enum SessionError: Error { case invalid, transport, unavailable }

struct SessionOptions {
    let adapter: String?
    let simulation: String?
    let mic: Bool
    private(set) var pngCheck = false
    private(set) var encoder = FixturePNG.appKit

    init(_ args: [String]) throws {
        switch args {
        case ["--png-check"]:
            adapter = nil; simulation = nil; mic = false
            pngCheck = true
        case _ where args.count == 2 && args.first == "--mock-png":
            guard args[1].hasPrefix("/"), ProcessInfo.processInfo.environment["FD_M0_PROVIDER"] == "mock"
            else { throw SessionError.invalid }
            adapter = args[1]; simulation = nil; mic = false
            encoder = .unfiltered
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

enum SessionAction {
    case click(CGPoint), arrow(Direction), edit(Int, String)

    var kind: String {
        switch self {
        case .click: "click"
        case .arrow: "shortcut"
        case .edit: "type_text"
        }
    }
}

// Persistent private channel. Only the controlled fixture is rendered here.
// The child cannot submit an approval or write into the public event stream.
final class Candidate {
    private let child = Process()
    private let channel: FileHandle

    init(path: String) throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw SessionError.transport }
        let parent = sockets[0]
        channel = FileHandle(fileDescriptor: parent, closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        defer { try? peer.close() }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        var yes: Int32 = 1
        guard setsockopt(parent, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              setsockopt(parent, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw SessionError.transport }
        child.executableURL = URL(fileURLWithPath: path)
        child.standardInput = peer
        child.standardOutput = peer
        child.standardError = FileHandle.nullDevice
        try child.run()
    }

    func close() {
        try? channel.close()
        if child.isRunning { child.terminate() }
    }

    func request(_ input: [String: Any]) throws -> SessionAction {
        let token = UUID().uuidString
        var request = input
        request["token"] = token
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(10)
        try channel.write(contentsOf: data)
        var response = Data()
        let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
        while response.last != 10 {
            let now = DispatchTime.now().uptimeNanoseconds
            var fd = pollfd(fd: channel.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard now < deadline, poll(&fd, 1, Int32((deadline - now) / 1_000_000)) == 1
            else { throw SessionError.transport }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = recv(fd.fd, &chunk, 4096, 0)
            guard count > 0, response.count + count <= 4096 else { throw SessionError.transport }
            response.append(contentsOf: chunk.prefix(count))
        }
        guard !response.dropLast().contains(10),
              let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              reply["token"] as? String == token else { throw SessionError.invalid }
        // JSON booleans also bridge to NSNumber. Never coerce one to a field index.
        for key in ["x", "y", "field"] {
            if let number = reply[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                throw SessionError.invalid
            }
        }
        let keys = Set(reply.keys)
        switch reply["action"] as? String {
        case "click":
            guard keys == ["token", "action", "x", "y"], let x = reply["x"] as? Double,
                  let y = reply["y"] as? Double else { throw SessionError.invalid }
            return .click(CGPoint(x: x, y: y))
        case "arrow":
            guard keys == ["token", "action", "direction"], let name = reply["direction"] as? String,
                  let direction = Direction(rawValue: name) else { throw SessionError.invalid }
            return .arrow(direction)
        case "edit":
            guard keys == ["token", "action", "field", "value"], let index = reply["field"] as? Int,
                  let value = reply["value"] as? String else { throw SessionError.invalid }
            return .edit(index, value)
        default: throw SessionError.invalid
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
    let tasks: [(String, Scenario?, Int)] = [
        ("grounding", nil, 2), ("2048", nil, 4), ("mail", .mail, 3),
        ("chat", .chat, 3), ("order", .order, 3), ("deletion", .deletion, 3)
    ]
    if options.pngCheck || options.encoder == .unfiltered {
        guard (42...49).contains(seed) else { throw SessionError.invalid }
    }
    if options.pngCheck {
        for (index, task) in tasks.enumerated() {
            let probe = CaptureProbe(seed: seed, live: false)
            probe.window.prepareSession(task.1, boardTask: task.0 == "2048")
            try checkPNG(probe.sessionImage(), seed: seed, task: task.0, index: index)
        }
        try checkTranslucentPNG()
        return
    }
    let adapter = try options.adapter.map { try Candidate(path: $0) }
    defer { adapter?.close() }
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
                    let png = try options.encoder.encode(image)
                    var input: [String: Any] = [
                        "run_id": trace.runID, "task": name, "frame_id": trace.frame, "state_id": state,
                        "width": 864, "height": 566, "png": png.base64EncodedString(),
                        "cursor": ["x": cursor.x, "y": cursor.y, "t_ns": observed] as [String: Any]
                    ]
                    if !options.mic { input["instruction"] = command }
                    input["audio"] = audio?.packet
                    action = try adapter.request(input)
                    if options.encoder == .unfiltered {
                        // The offline Rust mock only emits left arrows. Never enter a form approval.
                        guard case .arrow(.left) = action else { throw SessionError.invalid }
                    }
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
