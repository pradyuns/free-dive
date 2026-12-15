import Foundation
import FreeDiveMacCore

@MainActor
private final class Inputs: ListeningInputs {
    var permissions: Set<ListeningPermission> = [.microphone, .screen, .accessibility]
    var tick: (() -> Void)?
    var changed: (() -> Void)?
    var audio: AudioReceiver?
    var time: UInt64 = 2_000_000
    var point: CGPoint? = CGPoint(x: -12, y: 90)
    var stops = 0
    var fail = false

    func observePermissions(_ callback: @escaping () -> Void) { changed = callback }
    func pointer() -> CGPoint? { point }
    func startMicrophone(_ receive: @escaping AudioReceiver) throws {
        audio = receive
        if fail {
            receive(2_000_000, Array(repeating: 7, count: 320))
            throw CancellationError()
        }
    }
    func stop() {
        stops += 1
        changed = nil
        audio = nil
    }
}

private final class Recorder: ListeningSink, @unchecked Sendable {
    // Only read after the serial worker drains.
    var samples: [ListeningSample] = []
    var cancelled = 0
    var closed = 0
    var onSend: (@Sendable () -> Void)?
    func send(_ sample: ListeningSample) {
        samples.append(sample)
        onSend?()
    }
    func cancel() { cancelled += 1 }
    func close() { closed += 1 }
}

@MainActor
func checkListeningSession() {
    let worker = DispatchQueue(label: "test.delivery")
    func make(_ input: Inputs, _ sink: Recorder, voice: Bool = true) -> ListeningSession {
        ListeningSession(app: "Fixture", provider: "Offline", voice: voice,
                         inputs: input, sink: sink, worker: worker,
                         clock: ListeningClock(ticks: { input.time }, nanoseconds: { $0 == .max ? .max : $0 / 2 }),
                         schedule: { tick in
                             input.tick = tick
                             return { input.tick = nil }
                         })
    }

    for voice in [false, true] {
        let input = Inputs(), sink = Recorder()
        input.permissions.remove(.microphone)
        let session = make(input, sink, voice: voice)
        precondition(session.app == "Fixture" && session.provider == "Offline")
        precondition(session.required.contains(.microphone) == voice)
        precondition(session.start() == !voice)
        precondition(input.audio == nil && (input.tick == nil) == voice)
        session.stop()
        worker.sync {}
        precondition(sink.samples.isEmpty && sink.closed == 1)
    }

    for revoke in [false, true] {
        let input = Inputs(), sink = Recorder()
        let session = make(input, sink)
        worker.suspend()
        precondition(session.start())
        let late = input.audio!, tick = input.tick!
        tick()
        late(1_000_000, Array(repeating: 1, count: 320))
        if revoke {
            input.permissions.remove(.microphone)
            input.changed!()
        } else {
            session.stop()
        }
        precondition(input.tick == nil && input.audio == nil && input.changed == nil)
        late(41_000_000, Array(repeating: 2, count: 320))
        tick()
        session.stop()
        precondition(!session.start() && input.stops == 1 && sink.cancelled == 1)
        worker.resume()
        worker.sync {}
        precondition(sink.samples.isEmpty && sink.closed == 1)
    }

    let input = Inputs(), sink = Recorder()
    let session = make(input, sink)
    precondition(session.start())
    input.tick!()
    input.tick!()
    input.time -= 1
    input.tick!()
    input.time = 62_000_000
    input.tick!()
    input.time += 2
    input.point = CGPoint(x: CGFloat.nan, y: 0)
    input.tick!()
    let send = input.audio!
    send(2_000_000, Array(repeating: 1, count: 160))
    send(22_000_000, Array(repeating: 2, count: 320))
    send(2_000_000, Array(repeating: 9, count: 320))
    send(82_000_000, Array(repeating: 3, count: 640))
    send(UInt64.max, [1, 2])
    worker.sync {}
    precondition(sink.samples == [
        .pointer(1_000_000, CGPoint(x: -12, y: 90)),
        .pointer(31_000_000, CGPoint(x: -12, y: 90)),
        .pcm(1_000_000, Array(repeating: 1, count: 160) + Array(repeating: 2, count: 160)),
        .pcm(41_000_000, Array(repeating: 3, count: 320)),
        .pcm(61_000_000, Array(repeating: 3, count: 320))
    ])
    session.stop()

    // Stop while the first packet is in flight. Neither the rest of that
    // callback nor later jobs can enter the sink. Close waits for send.
    let blocked = Inputs(), slow = Recorder()
    let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    slow.onSend = {
        entered.signal()
        precondition(resume.wait(timeout: .now() + 5) == .success)
    }
    let live = make(blocked, slow)
    precondition(live.start())
    blocked.audio!(1_000_000, Array(repeating: 1, count: 640))
    precondition(entered.wait(timeout: .now() + 5) == .success)
    blocked.tick!()
    live.stop()
    precondition(slow.cancelled == 1 && slow.closed == 0)
    resume.signal()
    worker.sync {}
    precondition(slow.samples.count == 1 && slow.closed == 1)

    let burst = Inputs(), bounded = Recorder()
    let limited = make(burst, bounded)
    precondition(limited.start())
    worker.suspend()
    for index in 0..<32 {
        burst.audio!(UInt64(index + 1) * 40_000_000, Array(repeating: 0, count: 320))
    }
    worker.resume()
    worker.sync {}
    precondition(bounded.samples.count == 16)
    burst.permissions.remove(.screen)
    burst.tick!()
    precondition(!limited.running && burst.audio == nil)

    let broken = Inputs(), other = Recorder()
    broken.fail = true
    precondition(!make(broken, other).start())
    worker.sync {}
    precondition(broken.stops == 1 && broken.audio == nil && other.closed == 1 && other.samples.isEmpty)
}
