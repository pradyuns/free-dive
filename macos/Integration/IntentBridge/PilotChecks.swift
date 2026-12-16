import Foundation

extension Checks {
    static func checkStartup(root: String, mode: String) async throws {
        let path = root + "/" + mode
        func install() throws { try FileManager.default.linkItem(atPath: root + "/helper", toPath: path) }
        func records() -> [Substring] {
            let log = try? String(contentsOfFile: path + ".log", encoding: .utf8)
            return (log ?? "").split(separator: "\n")
        }
        func children() -> [pid_t] {
            records().filter { $0.first == "#" }.map { pid_t($0.dropFirst())! }
        }
        func allReaped() -> Bool {
            children().allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
        }
        func eventually(_ condition: () -> Bool) {
            let deadline = ContinuousClock.now + .seconds(1)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Timed out in \(mode)")
                usleep(1000)
            }
        }
        if mode != "startup-missing" { try install() }
        let start = ContinuousClock.now
        let pilot = PilotIntentBridge(starting: path)
        precondition(start.duration(to: .now) < .milliseconds(350))
        defer { pilot.close() }
        let discarded = Final(text: "discard")
        if mode == "startup-gated" || mode == "startup-close" {
            eventually { children().count == 1 }
            bounded {
                for _ in 0..<20 {
                    rejected { _ = try pilot.assess(discarded) }
                    rejected { try pilot.newTarget() }
                }
            }
            if mode == "startup-close" {
                let waiter = Task { await pilot.waitForStartup() }
                await Task.yield()
                bounded { pilot.close(); pilot.close() }
                let ready = await waiter.value
                precondition(!ready)
                eventually { allReaped() }
                rejected { _ = try pilot.assess(discarded) }
                precondition(records().count == 1)
                return
            }
            try Data().write(to: URL(fileURLWithPath: path + ".go"))
        }

        let ready = await pilot.waitForStartup()
        let failed = mode != "startup-ready" && mode != "startup-gated"
        precondition(ready == !failed && start.duration(to: .now) < .seconds(3))
        if failed {
            let expected = mode == "startup-missing" ? 0 : 1
            eventually { allReaped() }
            let stillFailed = await pilot.waitForStartup()
            precondition(!stillFailed && children().count == expected)
            if mode == "startup-missing" { try install() }
            // Demand starts one replacement. The triggering request is never replayed.
            rejected { _ = try pilot.assess(discarded) }
            let recovered = await pilot.waitForStartup()
            precondition(recovered && children().count == expected + 1)
        }
        let stillReady = await pilot.waitForStartup()
        precondition(stillReady)
        let result = try pilot.assess(Final(text: "first fresh"))
        precondition(result == "prepare")
        pilot.close()
        eventually { allReaped() }
        precondition(records().filter { $0.first != "#" } == ["99\tfirst fresh"])
        let closed = await pilot.waitForStartup()
        precondition(!closed)
    }

    static func checkRecovery(root: String, mode: String) throws {
        let path = root + "/" + mode
        try FileManager.default.linkItem(atPath: root + "/helper", toPath: path)
        let pilot = try PilotIntentBridge(path: path)
        defer { pilot.close() }

        func records() -> [Substring] {
            let log = try? String(contentsOfFile: path + ".log", encoding: .utf8)
            return (log ?? "").split(separator: "\n")
        }
        func children() -> [pid_t] {
            records().filter { $0.first == "#" }.map { pid_t($0.dropFirst())! }
        }
        func eventually(_ condition: () -> Bool) {
            let deadline = ContinuousClock.now + .seconds(1)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Timed out in \(mode)")
                usleep(1000)
            }
        }
        func reaped(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }

        let first = Final(text: "first")
        if mode == "pilot-reset" {
            let result = try pilot.assess(first)
            precondition(result == "hold")
            rejected { try pilot.newTarget() }
        } else {
            rejected { _ = try pilot.assess(first) }
        }
        eventually { children().count == 2 }
        let initial = children()
        eventually { reaped(initial[0]) }
        if mode == "pilot-retry" {
            eventually { reaped(initial[1]) }
            usleep(50000)
            precondition(children() == initial)
            rejected { _ = try pilot.assess(Final(text: "discard")) }
            eventually { children().count == 3 }
        } else {
            // The second handshake is gated. No call may wait for it.
            bounded {
                for _ in 0..<20 {
                    rejected { _ = try pilot.assess(Final(text: "discard")) }
                    rejected { try pilot.newTarget() }
                }
            }
            if mode == "pilot-close" {
                bounded { pilot.close(); pilot.close() }
                eventually { reaped(initial[1]) }
                rejected { try pilot.newTarget() }
                rejected { _ = try pilot.assess(first) }
                precondition(children() == initial)
                return
            }
            try Data().write(to: URL(fileURLWithPath: path + ".go"))
        }

        // Keep the main actor occupied throughout recovery. Only the first
        // successful call should appear on the wire.
        let fresh = Final(text: "fresh")
        var expected: [Substring] = ["99\tfirst"]
        if mode == "pilot-exit" {
            eventually { (try? pilot.assess(fresh)) == "prepare" }
            expected.append("99\tfresh")
        } else {
            eventually { (try? pilot.newTarget()) != nil }
            expected.append("new-target")
        }
        try bounded {
            for _ in 0..<100 {
                let result = try pilot.assess(fresh)
                precondition(result == "prepare")
            }
        }
        pilot.close()
        let pids = children()
        precondition(pids.count == (mode == "pilot-retry" ? 3 : 2))
        eventually { pids.allSatisfy(reaped) }
        let requests = records().filter { $0.first != "#" }
        precondition(requests == expected + Array(repeating: "99\tfresh", count: 100))
        rejected { _ = try pilot.assess(fresh) }
    }
}
