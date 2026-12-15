import CoreAudio
import Foundation
import FreeDiveMacCore

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func update<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
    var current: Value { update { $0 } }
}

private final class Inputs: ListeningInputs {
    struct State {
        var permissions: Set<ListeningPermission> = [.microphone, .screen, .accessibility]
        var tick: (@Sendable () -> Void)?
        var changed: (@Sendable () -> Void)?
        var audio: AudioReceiver?
        var report: (@Sendable (ListeningFailure) -> Void)?
        var cleanup: (@Sendable () -> Void)?
        var time: UInt64 = 0
        var point: CGPoint? = CGPoint(x: -12, y: 90)
        var stops = 0
        var owner: UUID?
        var readDelay: UInt64 = 0
        var resetClock = false
        var fail = false
        var duringStart: (@Sendable (AudioReceiver) -> Void)?
        var afterClockRead: (@Sendable () -> Void)?
    }
    let state = Box(State())
    var permissions: Set<ListeningPermission> { state.current.permissions }
    func observePermissions(_ id: UUID, _ callback: @escaping @Sendable () -> Void) {
        state.update { $0.owner = id; $0.changed = callback }
    }
    func pointer() -> CGPoint? {
        state.update {
            if $0.resetClock { $0.time = 24_000_000 } else { $0.time += $0.readDelay }
            return $0.point
        }
    }
    func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver) throws {
        try state.update {
            guard $0.owner == id else { throw CancellationError() }
            $0.audio = receive
        }
        state.current.duringStart?(receive)
        if state.current.fail {
            receive(0, Array(repeating: 7, count: 320))
            throw CancellationError()
        }
    }
    func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver,
                         onFailure: @escaping @Sendable (ListeningFailure) -> Void) throws {
        try startMicrophone(id, receive)
        state.update { if $0.owner == id { $0.report = onFailure } }
    }
    func stop(_ id: UUID) {
        state.update {
            guard $0.owner == id else { return }
            $0.stops += 1
            $0.owner = nil
            $0.changed = nil
            $0.audio = nil
            $0.report = nil
            // Gate callbacks first. Cleanup only enqueues work, even when
            // stop was called by the converter itself.
            $0.cleanup?()
            $0.cleanup = nil
        }
    }
}

// Synthetic adapter. Only queue touches converter after initialization.
private final class PCMWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "test.converter")
    private let converter: ListeningPCMConverter

    init(_ source: Inputs, beforeReceive: @escaping @Sendable () -> Void = {}) {
        let registration = source.state.current
        let id = registration.owner!
        converter = try! ListeningPCMConverter(rate: 48_000, channels: 1, onFailure: registration.report!) {
            ticks, pcm in
            beforeReceive()
            let current = source.state.current
            if current.owner == id { current.audio?(AudioConvertHostTimeToNanos(ticks), pcm) }
        }
        source.state.update { state in
            precondition(state.owner == id)
            state.cleanup = { [self] in queue.async { [self] in converter.stop() } }
        }
    }

    func append(_ position: Int64) throws(ListeningFailure) {
        dispatchPrecondition(condition: .onQueue(queue))
        try converter.append(ListeningPCM(rate: 48_000, channels: 1, position: position,
                                           ticks: AudioConvertNanosToHostTime(UInt64(position) * 1_000_000 / 48),
                                           samples: Array(repeating: 0, count: 1200)))
    }
}

private final class Recorder: ListeningSink {
    struct State {
        var samples: [ListeningSample] = []
        var cancelled = 0
        var closed = 0
        var approval = true
        var attempts = 0
    }
    let state = Box(State())
    let onCancel: @Sendable () -> Void
    let beforeCommit: @Sendable () -> Void
    let failure: ListeningFailure?
    init(failure: ListeningFailure? = nil, onCancel: @escaping @Sendable () -> Void = {},
         beforeCommit: @escaping @Sendable () -> Void = {}) {
        self.onCancel = onCancel
        self.failure = failure
        self.beforeCommit = beforeCommit
    }
    func send(_ sample: ListeningSample) throws(ListeningFailure) {
        state.update { $0.attempts += 1 }
        beforeCommit()
        if let failure { throw failure }
        let accepted = state.update {
            guard $0.cancelled == 0 else { return false }
            $0.samples.append(sample)
            return true
        }
        if !accepted { throw .cancelled }
    }
    func cancel() {
        onCancel()
        state.update { $0.cancelled += 1; $0.approval = false }
    }
    func close() { state.update { $0.closed += 1 } }
}

@MainActor
func checkListeningSession() {
    let worker = DispatchQueue(label: "test.delivery")
    func make(_ input: Inputs, _ sink: Recorder, voice: Bool = true, identity: Bool = false) -> ListeningSession {
        ListeningSession(app: "Fixture", provider: "Offline", voice: voice,
                         inputs: input, sink: sink, worker: worker,
                         clock: ListeningClock(ticks: {
                             let snapshot = input.state.update { state in
                                 defer { state.afterClockRead = nil }
                                 return state
                             }
                             snapshot.afterClockRead?()
                             return snapshot.time
                         },
                                               nanoseconds: { identity ? $0 : $0 / 3 * 125 + $0 % 3 * 125 / 3 }),
                         schedule: { tick in
                             input.state.update { $0.tick = tick }
                             return { input.state.update { $0.tick = nil } }
                         })
    }
    func ticks(_ ns: UInt64) -> UInt64 { ns * 3 / 125 }
    try! checkListeningPCM()
    do {
        let source = Inputs(), sink = Recorder()
        let session = make(source, sink, identity: true)
        precondition(session.start())
        let stale = source.state.current
        let pcm = PCMWorker(source)
        let done = DispatchSemaphore(value: 0)
        worker.suspend() // Keep a complete packet queued until after cancellation.
        pcm.queue.async {
            try! pcm.append(0)
            do { try pcm.append(1201); fatalError() }
            catch { precondition(error as? ListeningFailure == .discontinuity) }
            precondition(sink.state.current.cancelled == 1 && source.state.current.owner == nil)
            stale.audio!(0, Array(repeating: 1, count: 320))
            stale.report!(.clock)
            done.signal()
        }
        // Neither main nor the watchdog can help the converter stop delivery.
        precondition(done.wait(timeout: .now() + 5) == .success)
        worker.resume()
        worker.sync {}
        session.stop()
        precondition(!session.running && session.failure == .discontinuity)
        precondition(source.state.current.stops == 1 && sink.state.current.cancelled == 1)
        precondition(sink.state.current.attempts == 0 && sink.state.current.closed == 1)

        let fresh = Recorder(), next = make(source, fresh, identity: true)
        precondition(next.start())
        stale.report!(.invalid)
        source.stop(stale.owner!)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let active = PCMWorker(source) {
            entered.signal()
            precondition(resume.wait(timeout: .now() + 5) == .success)
        }
        active.queue.async { try! active.append(0) }
        precondition(entered.wait(timeout: .now() + 5) == .success)
        precondition(next.running && fresh.state.current.cancelled == 0)
        next.stop() // Another thread is still inside append.
        precondition(source.state.current.owner == nil)
        resume.signal()
        active.queue.sync {
            do { try active.append(1200); fatalError() }
            catch { precondition(error as? ListeningFailure == .cancelled) }
        }
        worker.sync {}
        precondition(fresh.state.current.attempts == 0 && fresh.state.current.cancelled == 1)
    }
    for rate in [44_100, 48_000] {
        let source = Inputs(), record = Recorder()
        let session = make(source, record, identity: true)
        precondition(session.start())
        let audio = source.state.current.audio!
        let converter = try! ListeningPCMConverter(rate: rate, channels: 1) { ticks, pcm in
            audio(AudioConvertHostTimeToNanos(ticks), pcm)
        }
        // 100 ppm over ten seconds exceeds the stamp noise budget. Delivery
        // must see and follow that drift without dropping a frame.
        let silence = [Float](repeating: 0, count: rate / 50)
        for i in 0...500 {
            let ns = UInt64(i) * 20_002_000
            source.state.update { $0.time = ns + 20_002_000 }
            try! converter.append(ListeningPCM(rate: rate, channels: 1, position: Int64(i * silence.count),
                                               ticks: AudioConvertNanosToHostTime(ns), samples: silence))
            worker.sync {}
        }
        let frames = record.state.current.samples
        precondition(session.running && frames.count == 500)
        for (i, frame) in frames.enumerated() {
            guard case .pcm(let time, let pcm) = frame else { fatalError() }
            precondition(pcm.count == 320 && pcm.allSatisfy { $0 == 0 })
            precondition(abs(Int64(time) - Int64(i) * 20_002_000) < 610_000)
        }
        session.stop()
        converter.stop()
    }
    let frame = Array(repeating: Int16(1), count: 320)
    for voice in [false, true] {
        let input = Inputs(), sink = Recorder()
        input.state.update { _ = $0.permissions.remove(.microphone) }
        let session = make(input, sink, voice: voice)
        precondition(session.app == "Fixture" && session.provider == "Offline")
        precondition(session.required.contains(.microphone) == voice)
        precondition(session.start() == !voice && input.state.current.audio == nil)
        session.stop()
        worker.sync {}
        precondition(sink.state.current.closed == 1)
    }

    // The engine can stamp its first buffer before startMicrophone returns.
    for preConsent in [false, true] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        source.state.update {
            $0.time = 100_000_000
            $0.duringStart = { [unowned source] _ in
                source.state.update { $0.time += 30_000_000 }
            }
        }
        precondition(live.start())
        source.state.current.audio!(preConsent ? 99_999_999 : 105_000_000, frame)
        worker.sync {}
        if preConsent {
            precondition(live.failure == .clock && record.state.current.attempts == 0)
        } else {
            precondition(live.running && record.state.current.samples == [.pcm(105_000_000, frame)])
        }
        live.stop()
    }

    // Synchronous callbacks must never reach the sink during startup.
    for revoke in [false, true] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        source.state.update {
            $0.duringStart = { [unowned source] receive in
                receive(0, frame)
                worker.sync {}
                precondition(record.state.current.attempts == 0)
                source.state.update {
                    $0.time = 30_000_000
                    if revoke { $0.permissions.remove(.microphone) }
                }
            }
        }
        precondition(live.start() == !revoke)
        if revoke {
            precondition(live.failure == .denied && source.state.current.audio == nil)
        } else {
            let tick = source.state.current.tick!
            source.state.update { $0.point = nil; $0.time += 319_999_999 }
            tick()
            precondition(live.running)
            source.state.update { $0.time += 1 }
            tick()
            precondition(live.failure == .discontinuity)
        }
        worker.sync {}
        precondition(record.state.current.attempts == 0 && record.state.current.closed == 1)
    }

    // A callback wins the delivery lock after the poll sampled an older time.
    do {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        precondition(live.start())
        source.state.update {
            $0.time = 20_000_000
            $0.afterClockRead = { [unowned source] in
                source.state.update { $0.time += 1 }
                source.state.current.audio!(0, frame)
            }
        }
        source.state.current.tick!()
        worker.sync {}
        precondition(live.running && record.state.current.samples == [
            .pcm(0, frame), .pointer(20_000_000, CGPoint(x: -12, y: 90))
        ])
        live.stop()
    }

    // No first callback, or a stopped tap after valid silent PCM. A nil
    // pointer and a suspended worker must not delay approval invalidation.
    for startedAudio in [false, true] {
        let source = Inputs()
        let record = Recorder(onCancel: {
            let state = source.state.current
            precondition(state.audio != nil && state.tick != nil && state.stops == 0)
        })
        let live = make(source, record, identity: true)
        source.state.update { $0.time = 10_000_000_000; $0.point = nil }
        precondition(live.start())
        let tick = source.state.current.tick!, audio = source.state.current.audio!
        if startedAudio {
            for _ in 0..<50 {
                let stamp = source.state.current.time
                source.state.update { $0.time += 20_000_000 }
                audio(stamp, Array(repeating: 0, count: 320))
                tick()
                worker.sync {}
            }
            precondition(record.state.current.samples.count == 50)
        }
        worker.suspend()
        source.state.update { $0.time += 319_999_999 }
        tick()
        precondition(live.running && record.state.current.approval)
        source.state.update { $0.time += 1 }
        tick()
        precondition(!live.running && live.failure == .discontinuity && !record.state.current.approval)
        precondition(source.state.current.audio == nil && source.state.current.tick == nil)
        tick()
        audio(source.state.current.time, frame)
        live.stop()
        precondition(record.state.current.cancelled == 1 && source.state.current.stops == 1)
        worker.resume()
        worker.sync {}
        precondition(record.state.current.closed == 1)
    }

    for late in [false, true] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        source.state.update { $0.time = 10_000_000_000 }
        precondition(live.start())
        if late { source.state.update { $0.time += 320_000_000 } }
        source.state.current.audio!(late ? source.state.current.time : 0, frame)
        precondition(live.failure == (late ? .discontinuity : .clock) && !record.state.current.approval)
        worker.sync {}
        precondition(record.state.current.samples.isEmpty)
    }

    let shared = Inputs()
    var first: ListeningSession? = make(shared, Recorder())
    precondition(first!.start())
    let old = shared.state.current
    first = nil
    let second = make(shared, Recorder())
    precondition(second.start())
    old.audio!(0, frame)
    old.changed!()
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(second.running && shared.state.current.audio != nil && shared.state.current.changed != nil)
    second.stop()

    for revoke in [false, true] {
        let input = Inputs(), sink = Recorder()
        let session = make(input, sink)
        worker.suspend()
        precondition(session.start())
        let late = input.state.current.audio!, tick = input.state.current.tick!
        tick()
        late(0, frame)
        if revoke {
            input.state.update { _ = $0.permissions.remove(.microphone) }
            input.state.current.changed!()
        } else { session.stop() }
        precondition(input.state.current.tick == nil && input.state.current.audio == nil)
        late(ticks(20_000_000), frame)
        tick()
        session.stop()
        precondition(!session.start() && input.state.current.stops == 1 && sink.state.current.cancelled == 1)
        worker.resume()
        worker.sync {}
        precondition(sink.state.current.samples.isEmpty && sink.state.current.closed == 1)
    }

    let input = Inputs(), sink = Recorder()
    let session = make(input, sink, voice: false)
    precondition(session.start())
    let tick = input.state.current.tick!
    input.state.update { $0.point = nil }
    tick()
    input.state.update { $0.point = CGPoint(x: CGFloat.nan, y: 0) }
    tick()
    input.state.update {
        $0.point = CGPoint(x: -12, y: 90)
        $0.time = 240_000_000
        $0.resetClock = true
    }
    tick()
    worker.sync {}
    precondition(sink.state.current.samples.isEmpty)
    input.state.update { $0.resetClock = false; $0.readDelay = 480_000 }
    tick()
    worker.sync {}
    input.state.update { $0.time = 24_000_000; $0.readDelay = 0 }
    tick()
    worker.suspend()
    for _ in 1...30 {
        input.state.update { $0.time += 480_000 }
        tick()
    }
    worker.resume()
    worker.sync {}
    precondition(sink.state.current.samples == [
        .pointer(1_000_000_000, CGPoint(x: -12, y: 90)),
        .pointer(1_600_000_000, CGPoint(x: -12, y: 90))
    ])
    input.state.update { _ = $0.permissions.remove(.screen) }
    tick()
    precondition(!session.running && input.state.current.audio == nil)

    for (count, jitter) in [(160, 1), (64, 300_000)] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        precondition(live.start())
        let audio = source.state.current.audio!
        for n in 0..<10 {
            let ns = 1_000_000 + n * count * 62_500 + (n.isMultiple(of: 2) ? jitter : -jitter)
            source.state.update { $0.time = UInt64(ns) }
            audio(UInt64(ns), Array(repeating: 1, count: count))
        }
        worker.sync {}
        let anchor = UInt64(1_000_000 + jitter)
        let expected = (0..<(count / 32)).map { ListeningSample.pcm(anchor + UInt64($0) * 20_000_000, frame) }
        precondition(record.state.current.samples == expected && live.running)
        live.stop()
    }

    // Adjacent packet stamps can carry the slew of a whole capture callback.
    for size in [512, 1024, 1600, 4096] {
        for ppm in [-100, 100] {
            let source = Inputs(), record = Recorder()
            let live = make(source, record, identity: true)
            precondition(live.start())
            let audio = source.state.current.audio!
            var previous: UInt64?
            var checked = 0
            for n in 0..<(240_000 / size) {
                let nominal = n * size * 62_500
                let host = 1_000_000 + nominal + nominal * ppm / 1_000_000
                let stamp = host + (n.isMultiple(of: 2) ? 300_000 : -300_000)
                source.state.update { $0.time = UInt64(host + size * 62_500) }
                audio(UInt64(stamp), Array(repeating: 1, count: size))
                worker.sync {}
                precondition(live.running)
                let batch = record.state.update { state in
                    defer { state.samples.removeAll(keepingCapacity: true) }
                    return state.samples
                }
                for case .pcm(let start, let samples) in batch {
                    if let previous {
                        let pair = SpeechPackets()
                        do {
                            try pair.append(startNs: previous, samples: frame)
                            try pair.append(startNs: start, samples: samples)
                        } catch {
                            preconditionFailure("Rejected valid callback of \(size) samples, gap \(start - previous)")
                        }
                        pair.cancel()
                        checked += 1
                    }
                    previous = start
                }
            }
            precondition(checked > 700)
            live.stop()
        }
    }

    // Ten minutes at either clock extreme. Compare every frame with the
    // unjittered host timeline and distinguish individual samples across seams.
    let ramp = (0..<(65_536 + 320)).map { Int16(truncatingIfNeeded: $0) }
    for ppm in [-100, 100] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record)
        precondition(live.start())
        let audio = source.state.current.audio!
        var last: Int?
        for n in 0..<30_000 {
            let host = 1_000_017 + n * (20_000_000 + ppm * 20)
            let stamp = host + (n.isMultiple(of: 2) ? 300_000 : -300_000)
            let index = n * 320 % 65_536
            let samples = Array(ramp[index..<(index + 320)])
            source.state.update { $0.time = ticks(UInt64(host + 20_000_000)) }
            audio(ticks(UInt64(stamp)), samples)
            worker.sync {}
            precondition(live.running, "Clock drift stopped capture at packet \(n), \(ppm) ppm")
            let batch = record.state.update { state in
                defer { state.samples.removeAll(keepingCapacity: true) }
                return state.samples
            }
            guard batch.count == 1, case .pcm(let time, let pcm) = batch[0] else {
                preconditionFailure("Expected one frame")
            }
            precondition(pcm == samples && abs(Int(time) - host) <= 601_000)
            if let last { precondition(abs(Int(time) - last - 20_000_000) <= 3_000) }
            last = Int(time)
        }
        live.stop()
    }

    // Timestamp errors persist across callbacks, including intervening
    // on-time packets. No new jitter allowance per packet.
    for losses in [[500_000, 500_000], [937_500, 0, 937_500], [2_000_000]] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record)
        precondition(live.start())
        let audio = source.state.current.audio!
        var stamp = 0
        audio(0, frame)
        for loss in losses {
            stamp += 20_000_000 + loss
            source.state.update { $0.time = ticks(UInt64(stamp)) }
            audio(ticks(UInt64(stamp)), frame)
        }
        precondition(live.failure == .discontinuity && !record.state.current.approval)
    }

    // Opposing jitter hides the first 15 missing samples. Even after a
    // clean interval the second such loss must invalidate the approval.
    do {
        let source = Inputs(), record = Recorder()
        let live = make(source, record)
        precondition(live.start())
        let audio = source.state.current.audio!
        for stamp in [1_300_000, 21_637_500, 41_637_500] {
            source.state.update { $0.time = ticks(UInt64(stamp)) }
            audio(ticks(UInt64(stamp)), frame)
            precondition(live.running)
        }
        source.state.update { $0.time = ticks(62_575_000) }
        audio(ticks(62_575_000), frame)
        precondition(live.failure == .discontinuity && !record.state.current.approval)
    }

    for ahead in [300_000, 400_000, 4_000_000] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record)
        source.state.update { $0.time = ticks(1_000_000_000) }
        precondition(live.start())
        source.state.current.audio!(ticks(1_000_000_000 + UInt64(ahead)), frame)
        precondition(ahead == 300_000 ? live.running : live.failure == .clock)
        live.stop()
    }

    let splice = Inputs(), joined = Recorder()
    let overlap = make(splice, joined)
    precondition(overlap.start())
    splice.state.current.audio!(0, Array(frame.prefix(160)))
    let tail = Array(repeating: Int16(2), count: 160)
    splice.state.update { $0.time = ticks(8_000_000) }
    splice.state.current.audio!(ticks(8_000_000), Array(frame.prefix(32)) + tail)
    worker.sync {}
    precondition(joined.state.current.samples == [.pcm(0, Array(frame.prefix(160)) + tail)])
    overlap.stop()

    // A 2 ms overlap needs matching samples and an integral sample offset.
    for aligned in [false, true] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        precondition(live.start())
        let audio = source.state.current.audio!
        audio(0, frame)
        source.state.update { $0.time = 18_000_000 }
        audio(aligned ? 18_000_000 : 17_999_999, aligned ? tail : frame)
        precondition(live.failure == .discontinuity && !record.state.current.approval)
    }

    // Two half frames. The second stamp forces a positive grid correction
    // of 1,000 ns, but the first sample still belongs to the original grid.
    do {
        let source = Inputs(), record = Recorder()
        let live = make(source, record, identity: true)
        precondition(live.start())
        let audio = source.state.current.audio!
        audio(0, Array(frame.prefix(160)))
        source.state.update { $0.time = 10_601_084 }
        audio(10_601_084, tail + frame)
        worker.sync {}
        precondition(record.state.current.samples == [
            .pcm(0, Array(frame.prefix(160)) + tail), .pcm(20_001_000, frame)
        ])
        live.stop()
    }

    // Loss must revoke an armed decision even with the serial worker stalled.
    for (time, count, reason) in [(50_000_000, 320, ListeningFailure.discontinuity),
                                  (10_000_000, 320, .discontinuity), (0, 320, .discontinuity),
                                  (30_000_000, 4097, .overflow), (30_000_000, 0, .discontinuity),
                                  (3_000_000_000, 320, .clock), (30_000_000, 320, .overflow)] {
        let source = Inputs(), record = Recorder()
        let live = make(source, record)
        precondition(live.start())
        worker.suspend()
        let audio = source.state.current.audio!
        source.state.update { $0.time = ticks(50_000_000) }
        audio(ticks(10_000_000), frame)
        audio(ticks(UInt64(time)), Array(repeating: 1, count: count))
        if live.running {
            for n in 2...16 {
                let stamp = ticks(10_000_000 + UInt64(n) * 20_000_000)
                source.state.update { $0.time = stamp }
                audio(stamp, frame)
            }
        }
        precondition(live.failure == reason && !record.state.current.approval)
        precondition(source.state.current.audio == nil)
        worker.resume()
        worker.sync {}
        precondition(record.state.current.samples.isEmpty && record.state.current.closed == 1)
    }

    for error in [ListeningFailure.busy, .stale, .invalid, .denied, .cancelled, .internalError] {
        let source = Inputs(), record = Recorder(failure: error)
        let live = make(source, record)
        precondition(live.start())
        source.state.current.audio!(0, frame + frame)
        worker.sync {}
        worker.sync {}
        precondition(live.failure == error && !live.running && source.state.current.audio == nil)
        precondition(record.state.current.attempts == 1 && record.state.current.closed == 1)
    }

    let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    let blocked = Inputs(), slow = Recorder(beforeCommit: {
        entered.signal()
        precondition(resume.wait(timeout: .now() + 5) == .success)
    })
    let live = make(blocked, slow)
    precondition(live.start())
    blocked.state.current.audio!(0, frame + frame)
    precondition(entered.wait(timeout: .now() + 5) == .success)
    blocked.state.current.tick!()
    live.stop()
    precondition(slow.state.current.cancelled == 1 && slow.state.current.closed == 0)
    precondition(blocked.state.current.audio == nil)
    resume.signal()
    worker.sync {}
    precondition(slow.state.current.samples.isEmpty && slow.state.current.closed == 1)

    let broken = Inputs(), other = Recorder()
    broken.state.update { $0.fail = true }
    precondition(!make(broken, other).start())
    worker.sync {}
    precondition(broken.state.current.stops == 1 && other.state.current.closed == 1 && other.state.current.samples.isEmpty)

    // Exercise the real timer with a stationary fake pointer while main waits.
    let polls = DispatchSemaphore(value: 0)
    let timerSink = Recorder(beforeCommit: { polls.signal() })
    let timerInputs = Inputs()
    let timer = ListeningSession(app: "Fixture", provider: "Offline", inputs: timerInputs, sink: timerSink)
    precondition(timer.start() && timerInputs.state.current.audio == nil)
    for _ in 0..<6 { precondition(polls.wait(timeout: .now() + 1) == .success) }
    timer.stop()
    let times = timerSink.state.current.samples.compactMap { sample -> UInt64? in
        if case .pointer(let time, _) = sample { return time }
        return nil
    }
    precondition(times.count >= 5)
    print("Synthetic pointer maximum gap (ns)", zip(times.dropFirst(), times).map(-).max()!)
}
