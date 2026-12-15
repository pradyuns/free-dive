import Foundation

public enum ListeningSample: Sendable, Equatable {
    case pointer(UInt64, CGPoint)
    case pcm(UInt64, [Int16])
}

public enum ListeningFailure: Error, Sendable {
    case invalid, stale, denied, cancelled, busy, internalError
    case capture, discontinuity, overflow, clock
}

/// One already-open handle per sink. Send and close run on one serial worker.
/// cancel MUST atomically invalidate the handle and all approvals, without
/// waiting for send. Even a send admitted before cancellation must check the
/// terminal state at commit and reject subsequent effects. A caller-side
/// active check cannot provide this guarantee. Cancellation runs first to
/// invalidate pending approvals immediately. A nonconforming blocking cancel
/// delays timer and microphone teardown and close, even though admission has
/// stopped. Close follows both send and cancel.
public protocol ListeningSink: Sendable {
    func send(_ sample: ListeningSample) throws(ListeningFailure)
    func cancel()
    func close()
}

/// Admission, packet assembly and terminal transition share one lock.
/// No source or sink calls under the lock. Only the worker calls send.
final class ListeningDelivery: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private let worker: DispatchQueue
    private let sink: any ListeningSink
    private let inputs: any ListeningInputs
    private let required: Set<ListeningPermission>
    private var ended = false
    private var captureFrom: UInt64?
    // 4096 samples at 16 kHz take 256 ms. Allow 64 ms for scheduling.
    private static let audioTimeout: UInt64 = 320_000_000
    private var lastAudioArrival: UInt64?
    private var reason: ListeningFailure?
    private var cancelTimer: ListeningSession.CancelTimer?
    private var pending = 0
    private var latest: ListeningSample?
    private var lastPointer: UInt64?
    private var packets = Packets()

    init(worker: DispatchQueue, sink: any ListeningSink, inputs: any ListeningInputs,
         required: Set<ListeningPermission>) {
        self.worker = worker
        self.sink = sink
        self.inputs = inputs
        self.required = required
    }

    var active: Bool { lock.withLock { captureFrom != nil && !ended } }
    var stopped: Bool { lock.withLock { ended } }
    var failure: ListeningFailure? { lock.withLock { reason } }

    func checkPermissions() -> Bool {
        guard required.isSubset(of: inputs.permissions) else { stop(.denied); return false }
        return !stopped
    }

    func enable(captureFrom: UInt64, now: UInt64) -> Bool {
        lock.withLock {
            guard !ended else { return false }
            self.captureFrom = captureFrom
            // Startup latency does not consume the first callback's deadline.
            if required.contains(.microphone) { lastAudioArrival = now }
            return true
        }
    }

    // Host arrival time, independent of stamp jitter, PCM amplitude and worker progress.
    private func audioExpired(now: UInt64) -> Bool {
        // An audio callback can overtake a poll after it reads the clock.
        guard let lastAudioArrival, now >= lastAudioArrival else { return false }
        return now - lastAudioArrival >= Self.audioTimeout
    }

    func checkAudioDeadline(now: UInt64) -> Bool {
        lock.lock()
        guard !ended else { lock.unlock(); return false }
        if audioExpired(now: now) {
            finishLocked(.discontinuity)
            return false
        }
        lock.unlock()
        return true
    }

    func install(_ cancel: @escaping ListeningSession.CancelTimer) {
        lock.lock()
        if ended { lock.unlock(); cancel(); return }
        cancelTimer = cancel
        lock.unlock()
    }

    func stop(_ failure: ListeningFailure? = nil) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        finishLocked(failure)
    }

    // Consume the lock so a detected loss cannot admit another job before stop.
    private func finishLocked(_ failure: ListeningFailure?) {
        ended = true
        reason = failure
        latest = nil
        packets = Packets()
        let cancel = cancelTimer
        cancelTimer = nil
        lock.unlock()
        sink.cancel()
        cancel?()
        inputs.stop(id)
        worker.async { [sink] in sink.close() }
    }

    private func plausible(_ time: UInt64, now: UInt64) -> Bool {
        time != .max && (time <= now || time - now <= Packets.jitter)
    }

    func pointer(_ time: UInt64, _ point: CGPoint, now: UInt64) {
        lock.withLock {
            guard captureFrom != nil, !ended, plausible(time, now: now),
                  point.x.isFinite, point.y.isFinite,
                  lastPointer.map({ time > $0 }) ?? true else { return }
            lastPointer = time
            // One replaceable position, independent of the audio budget.
            let scheduled = latest != nil
            latest = .pointer(time, point)
            guard !scheduled else { return }
            worker.async { [self] in
                let sample = lock.withLock {
                    defer { latest = nil }
                    return latest
                }
                if let sample { deliver(sample) }
            }
        }
    }

    func audio(_ time: UInt64, _ data: [Int16], now: UInt64) {
        lock.lock()
        guard let captureFrom, !ended else { lock.unlock(); return }
        // A late callback must not revive capture between poll ticks.
        guard !audioExpired(now: now) else { finishLocked(.discontinuity); return }
        guard time >= captureFrom, plausible(time, now: now) else { finishLocked(.clock); return }
        guard data.count <= 4096, pending < 16 else { finishLocked(.overflow); return }
        guard let frames = packets.append(time, data) else {
            finishLocked(.discontinuity)
            return
        }
        lastAudioArrival = now
        if !frames.isEmpty {
            pending += 1
            worker.async { [self] in
                defer { lock.withLock { pending -= 1 } }
                for frame in frames {
                    guard active else { break }
                    deliver(frame)
                }
            }
        }
        lock.unlock()
    }

    private func deliver(_ sample: ListeningSample) {
        guard active, checkPermissions() else { return }
        do { try sink.send(sample) }
        catch { stop(error) }
    }
}

private struct Packets {
    private static let step: UInt64 = 62_500
    // ±0.3 ms per stamp plus one tick of 125/3 ns conversion uncertainty.
    static let jitter: UInt64 = 300_042
    private var next: UInt64?
    private var previousTime: UInt64?
    private var previous: [Int16] = []
    private var partial: [Int16] = []
    private var partialStart: UInt64?

    // Possible true start offsets relative to the predicted sample grid.
    // Expand only by elapsed sample time at 128 ppm, then intersect with
    // each measurement. Loss inside this envelope cannot be distinguished
    // from clock skew or stamp noise without an independent sample counter.
    private var lower = -Int64(jitter)
    private var upper = Int64(jitter)
    private var drift: Int64 = 0

    mutating func append(_ time: UInt64, _ data: [Int16]) -> [ListeningSample]? {
        guard !data.isEmpty else { return nil }
        var trim = 0
        if let previousTime {
            guard time > previousTime else { return nil }
            let elapsed = time - previousTime
            let expected = UInt64(previous.count) * Self.step
            if elapsed < expected, expected - elapsed > 1_000_000 {
                // Only splice an exact repeated prefix measured against the
                // previous capture stamp, independent of output slew.
                let overlap = expected - elapsed
                guard overlap % Self.step == 0, overlap / Self.step < data.count else { return nil }
                trim = Int(overlap / Self.step)
                guard previous.suffix(trim).elementsEqual(data.prefix(trim)) else { return nil }
            }
        }
        let prefix = UInt64(trim) * Self.step
        guard time <= UInt64.max - prefix else { return nil }
        let observed = time + prefix
        let predicted = next ?? observed
        let distance = max(predicted, observed) - min(predicted, observed)
        // Bound the unsigned difference before converting to signed offsets.
        guard distance <= UInt64(Int64.max) - Self.jitter else { return nil }
        let error = observed >= predicted ? Int64(distance) : -Int64(distance)
        let noise = Int64(Self.jitter)
        lower = max(lower - drift, error - noise)
        upper = min(upper + drift, error + noise)
        guard lower <= upper else { return nil }

        // Preserve a quiet grid while within one stamp of the feasible range.
        // Slew timestamps only. Never resample or discard PCM to correct drift.
        let target = max(lower - noise, min(0, upper + noise))
        let adjustment = max(-drift, min(drift, target))
        guard predicted <= UInt64.max - adjustment.magnitude else { return nil }
        let grid = adjustment < 0 ? predicted - adjustment.magnitude : predicted + adjustment.magnitude
        lower -= adjustment
        upper -= adjustment
        let duration = UInt64(data.count - trim) * Self.step
        guard grid <= UInt64.max - duration else { return nil }
        drift = Int64(data.count - trim) * 8 // 8 ns per 62,500 ns sample
        previousTime = time
        previous = data
        next = grid + duration

        // A frame spanning callbacks retains its original first-sample time.
        var start = partialStart ?? grid
        let carried = partial.count
        partial.append(contentsOf: data.dropFirst(trim))
        var frames: [ListeningSample] = []
        var offset = 0
        while partial.count - offset >= 320 {
            frames.append(.pcm(start, Array(partial[offset..<(offset + 320)])))
            offset += 320
            start = grid + UInt64(offset - carried) * Self.step
        }
        partial.removeFirst(offset)
        partialStart = partial.isEmpty ? nil : start
        return frames
    }
}
