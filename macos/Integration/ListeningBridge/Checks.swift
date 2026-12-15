import CoreAudio
import Foundation
import os
import FreeDiveMacCore

private func expect(_ failure: ListeningFailure, _ operation: () throws -> Void) {
    do { try operation(); fatalError("Expected \(failure)") }
    catch { precondition(error as? ListeningFailure == failure, "Unexpected \(error)") }
}

@MainActor
private final class Inputs: ListeningInputs {
    private let allowed = OSAllocatedUnfairLock<Set<ListeningPermission>>(
        initialState: [.screen, .accessibility, .microphone])
    private let stops = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var permissions: Set<ListeningPermission> { allowed.withLock { $0 } }
    nonisolated var stopCount: Int { stops.withLock { $0 } }
    nonisolated func stop(_ id: UUID) { stops.withLock { $0 += 1 } }
    nonisolated func pointer() -> CGPoint? { CGPoint(x: -42, y: 7) }
    var receive: AudioReceiver?
    var report: (@Sendable (ListeningFailure) -> Void)?
    var changed: (@Sendable () -> Void)?
    func observePermissions(_ id: UUID, _ callback: @escaping @Sendable () -> Void) {
        changed = callback
    }
    func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver) { self.receive = receive }
    func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver,
                         onFailure: @escaping @Sendable (ListeningFailure) -> Void) {
        startMicrophone(id, receive)
        report = onFailure
    }
    func revoke() {
        allowed.withLock { $0 = [] }
        changed?()
    }
}

// Count calls at the session boundary, including attempts rejected by the adapter.
private final class Probe: ListeningSink {
    let sink: MockListeningSink
    private let events = OSAllocatedUnfairLock(initialState: [String]())
    init(_ sink: MockListeningSink) { self.sink = sink }
    var log: [String] { events.withLock { $0 } }
    func send(_ sample: ListeningSample) throws(ListeningFailure) {
        events.withLock { $0.append("send") }
        try sink.send(sample)
    }
    func cancel() {
        sink.cancel()
        events.withLock { $0.append("cancel") }
    }
    func close() {
        sink.verifyCoreCancellation()
        sink.close()
        events.withLock { $0.append("close") }
    }
}

private func checkInFlightSend(_ audio: ListeningSample) throws {
    let gate = MockListeningSink.SendGate()
    let sink = try MockListeningSink(generation: 3, gate: gate)
    let cancelled = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    let queue = DispatchQueue.global()
    queue.async(group: group) {
        // Admission already succeeded. Only Rust can reject this parked packet.
        expect(.cancelled) { try sink.send(audio) }
    }
    precondition(gate.borrowed.wait(timeout: .now() + 5) == .success, "PCM never admitted")
    queue.async(group: group) {
        sink.cancel()
        cancelled.signal()
    }
    precondition(cancelled.wait(timeout: .now() + 5) == .success, "Cancel blocked behind PCM")
    queue.async(group: group) { sink.close() }
    precondition(gate.closeWaiting.wait(timeout: .now() + 5) == .success, "Close never contended")
    gate.resume.signal()
    precondition(group.wait(timeout: .now() + 5) == .success, "Teardown stalled")
}

@main
enum Checks {
    @MainActor
    static func main() throws {
        expect(.invalid) { _ = try MockListeningSink(generation: 0) }
        let statuses: [(Int32, ListeningFailure)] = [
            (FD_INVALID, .invalid), (FD_STALE, .stale), (FD_DENIED, .denied),
            (FD_CANCELLED, .cancelled), (FD_BUSY, .busy), (FD_INTERNAL, .internalError),
            (-1, .internalError)
        ]
        for (status, failure) in statuses { expect(failure) { try MockListeningSink.check(status) } }

        let frame = [Int16](repeating: -3, count: 320)
        let audio = ListeningSample.pcm(1, frame)
        try checkInFlightSend(audio)
        let sink = try MockListeningSink(generation: 1)
        expect(.invalid) { try sink.send(.pcm(1, [0])) }
        expect(.invalid) { try sink.send(.pointer(1, CGPoint(x: Double.nan, y: 0))) }
        try sink.send(audio)
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            switch index % 3 {
            case 0: sink.cancel()
            case 1: sink.close()
            default:
                do { try sink.send(audio); fatalError("Duplicate accepted") }
                catch { precondition(error as? ListeningFailure == .cancelled || error as? ListeningFailure == .stale) }
            }
        }
        expect(.cancelled) { try sink.send(audio) }

        let start: UInt64 = 80_000_000
        let packet: UInt64 = 20_000_000
        for scenario in ["stop", "loss", "denied", "stale", "preSession", "lateAudio", "noStartup", "silentThenLost"] {
            let inputs = Inputs()
            let probe = Probe(try MockListeningSink(generation: 2))
            let worker = DispatchQueue(label: "check.delivery")
            var tick: (@Sendable () -> Void)?
            let now = OSAllocatedUnfairLock(initialState: start)
            let session = ListeningSession(
                app: "Fixture", provider: "Offline", voice: true, inputs: inputs, sink: probe,
                worker: worker, clock: ListeningClock(ticks: { now.withLock { $0 } }, nanoseconds: { $0 })
            ) { callback in
                tick = callback
                return {}
            }
            if scenario == "denied" {
                inputs.revoke()
                precondition(!session.start() && inputs.receive == nil && session.failure == .denied)
                worker.sync {}
                precondition(probe.log == ["cancel", "close"] && inputs.stopCount == 1)
                continue
            }
            precondition(session.start())
            if scenario == "preSession" {
                inputs.receive!(1, frame)
                worker.sync {}
                precondition(!session.running && session.failure == .clock)
                precondition(inputs.stopCount == 1 && probe.log == ["cancel", "close"])
                continue
            }
            if scenario == "lateAudio" {
                now.withLock { $0 += packet }
                inputs.receive!(start, frame)
                worker.sync {}
                precondition(session.running && probe.log == ["send"])
                // Contiguous sample stamps isolate arrival expiry from packet gaps. No poll.
                now.withLock { $0 += 320_000_000 }
                inputs.receive!(start + packet, frame)
                worker.sync {}
                precondition(!session.running && session.failure == .discontinuity, "Late PCM revived capture")
                precondition(inputs.stopCount == 1 && probe.log == ["send", "cancel", "close"])
                continue
            }
            if scenario == "noStartup" || scenario == "silentThenLost" {
                // Silent callbacks keep capture alive beyond the initial deadline.
                let packets = scenario == "noStartup" ? 0 : 17
                let silence = [Int16](repeating: 0, count: 320)
                for index in 0..<packets {
                    let stamp = start + UInt64(index) * packet
                    now.withLock { $0 = stamp + packet }
                    inputs.receive!(stamp, silence)
                    worker.sync {}
                }
                now.withLock { $0 += 319_999_999 }
                tick!()
                worker.sync {}
                let sends = Array(repeating: "send", count: packets + 1)
                precondition(session.running && probe.log == sends)
                now.withLock { $0 += 1 }
                tick!()
                worker.sync {}
                precondition(!session.running && session.failure == .discontinuity)
                precondition(inputs.stopCount == 1 && probe.log == sends + ["cancel", "close"])
                continue
            }
            let first = ListeningSample.pcm(start, frame)
            if scenario == "stale" {
                try probe.sink.send(first)
                now.withLock { $0 += packet }
                inputs.receive!(start, frame)
                worker.sync {}
                worker.sync {} // close enqueued by the failed send
                precondition(session.failure == .stale && probe.log == ["send", "cancel", "close"])
                continue
            }
            // Each callback stamps its first sample and arrives at the end of the buffer.
            now.withLock { $0 += packet / 2 }
            inputs.receive!(start, Array(frame.prefix(160)))
            now.withLock { $0 += packet / 2 }
            inputs.receive!(start + packet / 2, Array(frame.suffix(160)))
            tick!()
            worker.sync {}
            now.withLock { $0 += packet }
            tick!() // same position one poll later
            worker.sync {}
            precondition(session.running && probe.log == ["send", "send", "send"])
            // Rust maintains independent high-water marks. Bracket each to one ns.
            expect(.stale) { try probe.sink.send(first) }
            try probe.sink.send(.pcm(start + 1, frame))
            expect(.stale) { try probe.sink.send(.pointer(start + 2 * packet, .zero)) }
            try probe.sink.send(.pointer(start + 2 * packet + 1, .zero))

            let gate = DispatchSemaphore(value: 0)
            worker.async { precondition(gate.wait(timeout: .now() + 5) == .success) }
            now.withLock { $0 += packet }
            tick!()
            inputs.receive!(start + packet, frame)
            if scenario == "loss" { inputs.revoke() }
            session.stop()
            session.stop()
            precondition(!session.running && session.failure == (scenario == "loss" ? .denied : nil))
            precondition(probe.log == ["send", "send", "send", "cancel"])
            expect(.cancelled) { try probe.sink.send(first) }
            inputs.receive!(start + 2 * packet, frame)
            gate.signal()
            worker.sync {}
            precondition(inputs.stopCount == 1 && probe.log == ["send", "send", "send", "cancel", "close"])
        }
        try checkSourceGap()
        print("PASS Swift ListeningSession → Rust fd-core mock (synthetic inputs)")
    }

    @MainActor
    private static func checkSourceGap() throws {
        let inputs = Inputs()
        let probe = Probe(try MockListeningSink(generation: 3))
        let worker = DispatchQueue(label: "check.gap.delivery")
        let start: UInt64 = 1_000_000_000
        let now = OSAllocatedUnfairLock(initialState: start)
        let session = ListeningSession(
            app: "Fixture", provider: "Offline", voice: true, inputs: inputs, sink: probe,
            worker: worker, clock: ListeningClock(ticks: { now.withLock { $0 } }, nanoseconds: { $0 })
        ) { _ in {} } // No watchdog ticks.
        precondition(session.start())
        let receive = inputs.receive!
        let converter = try ListeningPCMConverter(rate: 48_000, channels: 1, onFailure: inputs.report!) {
            ticks, pcm in
            precondition(pcm.count >= 320)
            receive(AudioConvertHostTimeToNanos(ticks), pcm)
        }
        func chunk(_ position: Int64) -> ListeningPCM {
            ListeningPCM(rate: 48_000, channels: 1, position: position,
                         ticks: AudioConvertNanosToHostTime(start + UInt64(position) * 1_000_000 / 48),
                         samples: Array(repeating: 0, count: 1200))
        }
        worker.suspend() // Hold a complete packet and prevent close from cancelling the handle.
        now.withLock { $0 += 25_000_000 }
        try converter.append(chunk(0))
        precondition(session.running && probe.log.isEmpty)
        expect(.discontinuity) { try converter.append(chunk(1201)) }
        precondition(!session.running && session.failure == .discontinuity && probe.log == ["cancel"])
        probe.sink.verifyCoreCancellation()
        receive(start + 25_000_000, Array(repeating: 0, count: 320))
        inputs.report!(.clock)
        worker.resume()
        worker.sync {}
        precondition(session.failure == .discontinuity && inputs.stopCount == 1)
        precondition(probe.log == ["cancel", "close"])
    }
}
