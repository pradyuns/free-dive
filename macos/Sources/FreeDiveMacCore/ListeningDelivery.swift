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
/// active check cannot provide this guarantee. Close follows both calls.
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
    private var enabled = false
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

    var active: Bool { lock.withLock { enabled && !ended } }
    var stopped: Bool { lock.withLock { ended } }
    var failure: ListeningFailure? { lock.withLock { reason } }

    func checkPermissions() -> Bool {
        guard required.isSubset(of: inputs.permissions) else { stop(.denied); return false }
        return !stopped
    }

    func enable() -> Bool {
        lock.withLock {
            enabled = !ended
            return enabled
        }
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
        time != .max && (time <= now || time - now <= 5_000_000)
    }

    func pointer(_ time: UInt64, _ point: CGPoint, now: UInt64) {
        lock.withLock {
            guard enabled, !ended, plausible(time, now: now),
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
        guard enabled, !ended else { lock.unlock(); return }
        guard plausible(time, now: now) else { finishLocked(.clock); return }
        guard data.count <= 4096, pending < 16 else { finishLocked(.overflow); return }
        guard let frames = packets.append(time, data) else {
            finishLocked(.discontinuity)
            return
        }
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
    // Two stamps may each be off by 0.3 ms. Keep the original sample grid.
    private static let jitter: UInt64 = 1_000_000
    private var next: UInt64?
    private var previousTime: UInt64?
    private var previous: [Int16] = []
    private var partial: [Int16] = []

    mutating func append(_ time: UInt64, _ data: [Int16]) -> [ListeningSample]? {
        guard !data.isEmpty, previousTime.map({ time > $0 }) ?? true else { return nil }
        let grid = next ?? time
        var trim = 0
        if time > grid {
            guard time - grid <= Self.jitter else { return nil }
        } else if grid - time > Self.jitter {
            // Only splice a provable repeated prefix. Never guess missing speech.
            let overlap = grid - time
            guard overlap % Self.step == 0, overlap / Self.step < data.count else { return nil }
            trim = Int(overlap / Self.step)
            guard previous.suffix(trim).elementsEqual(data.prefix(trim)) else { return nil }
        }
        let duration = UInt64(data.count - trim) * Self.step
        guard grid <= UInt64.max - duration else { return nil }
        previousTime = time
        previous = data
        next = grid + duration
        var start = grid - UInt64(partial.count) * Self.step
        partial.append(contentsOf: data.dropFirst(trim))
        var frames: [ListeningSample] = []
        var offset = 0
        while partial.count - offset >= 320 {
            frames.append(.pcm(start, Array(partial[offset..<(offset + 320)])))
            start += 320 * Self.step
            offset += 320
        }
        partial.removeFirst(offset)
        return frames
    }
}
