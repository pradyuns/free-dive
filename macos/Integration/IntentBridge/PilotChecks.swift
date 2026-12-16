import Foundation

extension Checks {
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
