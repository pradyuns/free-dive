import Foundation

// Only the fields read by IntentBridge. No AppKit, recognition or devices.
struct Final {
    let text: String
    var speechEnd: UInt64? = nil
    var received: UInt64 = 99_000_000
}

@main @MainActor
struct Checks {
    // Each helper mode is selected by argv[0]. Changing the executable's
    // hard-link count under load led to intermittent SIGKILLs before the
    // fixture could complete its handshake.
    static func installFixture(root: String, at path: String) throws {
        let binary = URL(fileURLWithPath: root).appendingPathComponent("helper").path
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: binary)
        var image = stat()
        precondition(stat(binary, &image) == 0 && image.st_nlink == 1,
                     "Fixture aliases must leave the executable's link count unchanged")
    }

    static func bounded(_ body: () throws -> Void) rethrows {
        let start = ContinuousClock.now
        defer { precondition(start.duration(to: .now) < .milliseconds(350)) }
        try body()
    }

    static func rejected(_ body: () throws -> Void) {
        bounded {
            do { try body(); fatalError("accepted invalid exchange") }
            catch { precondition(!String(describing: error).contains("private")) }
        }
    }

    static func main() async throws {
        signal(SIGPIPE, SIG_DFL)
        alarm(30)
        let root = CommandLine.arguments[1]
        func phase(_ label: String) {
            FileHandle.standardError.write(Data(("Testing " + label + "\n").utf8))
        }
        var children = [pid_t]()
        func fixture(_ mode: String) throws -> IntentBridge {
            phase(mode)
            let path = root + "/" + mode
            try installFixture(root: root, at: path)
            let bridge = try IntentBridge(path: path)
            // macOS may spend longer than the IPC budget validating a new
            // binary. Time each failure only after the fixture is running.
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let value = try? String(contentsOfFile: path + ".ready", encoding: .utf8),
                   let pid = pid_t(value), pid > 0 {
                    children.append(pid)
                    return bridge
                }
                usleep(1000)
            }
            fatalError("fixture failed to start")
        }
        let request = Final(text: "private")
        rejected { _ = try IntentBridge(path: root + "/missing") }
        for mode in ["wrong-ready", "no-ready"] {
            let start = ContinuousClock.now
            do { _ = try fixture(mode); fatalError("Accepted invalid startup") }
            catch { precondition(start.duration(to: .now) < .seconds(3)) }
        }
        let cold = try fixture("cold")
        let firstAfterStartup = try cold.assess(request)
        precondition(firstAfterStartup == "hold")
        cold.close()
        let wire = try fixture("wire")
        try wire.newTarget()
        let scope = try wire.assess(Final(text: " draft\nnew-target\t text ", speechEnd: 42_000_000))
        precondition(scope == "navigate")
        bounded { wire.close(); wire.close() }
        rejected { try wire.newTarget() }
        for mode in ["exit", "partial", "invalid", "unknown", "extra", "flood", "hang", "slow", "late"] {
            let bridge = try fixture(mode)
            rejected { _ = try bridge.assess(request) }
            if mode == "late" { usleep(250_000) }
            rejected { _ = try bridge.assess(request) }
            rejected { try bridge.newTarget() }
            bounded { bridge.close() }
        }
        for mode in ["closed", "blocked"] {
            let bridge = try fixture(mode)
            let first = try bridge.assess(request)
            precondition(first == "hold")
            // The helper keeps stdout open even when its stdin is closed.
            if mode == "closed" {
                rejected { try bridge.newTarget() }
            } else {
                rejected {
                    for _ in 0..<32_768 { try bridge.newTarget() }
                }
            }
            rejected { _ = try bridge.assess(request) }
        }
        let oversized = try fixture("oversized")
        rejected { _ = try oversized.assess(Final(text: String(repeating: "x", count: 4097))) }
        var abandoned: IntentBridge? = try fixture("deinit")
        try abandoned?.newTarget()
        bounded { abandoned = nil }
        let deadline = ContinuousClock.now + .seconds(1)
        for pid in children {
            while kill(pid, 0) == 0 && ContinuousClock.now < deadline { usleep(1000) }
            precondition(kill(pid, 0) == -1 && errno == ESRCH)
        }
        print("IntentBridge adverse paths passed")
        for mode in ["pilot-exit", "pilot-timeout", "pilot-reset", "pilot-close", "pilot-retry"] {
            phase(mode)
            try checkRecovery(root: root, mode: mode)
        }
        for mode in ["startup-ready", "startup-gated", "startup-close", "startup-missing",
                     "startup-exit", "startup-invalid", "startup-timeout"] {
            phase(mode)
            try await checkStartup(root: root, mode: mode)
        }
        if CommandLine.arguments.count == 3 {
            phase("production")
            let pilot = PilotIntentBridge(starting: CommandLine.arguments[2])
            defer { pilot.close() }
            let ready = await pilot.waitForStartup()
            precondition(ready)
            let firstScope = try pilot.assess(Final(text: "draft text"))
            precondition(firstScope == "prepare")
            let bridge = try IntentBridge(path: CommandLine.arguments[2])
            defer { bridge.close() }
            var samples = [Double]()
            for i in 1...100 {
                try bridge.newTarget()
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try bridge.assess(Final(text: "draft a reply", received: UInt64(i) * 1_000_000))
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                precondition(result == "prepare")
            }
            print("100 production assessments, median ms", samples.sorted()[50], "max ms", samples.max()!)
        }
    }
}
