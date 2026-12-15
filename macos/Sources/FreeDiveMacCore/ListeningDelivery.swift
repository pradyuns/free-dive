import Foundation

public enum ListeningSample: Sendable, Equatable {
    case pointer(UInt64, CGPoint)
    case pcm(UInt64, [Int16])
}

/// One already-open session per sink. Send and close run on a serial worker.
/// Cancel must be terminal and safe concurrently with a send already in flight.
public protocol ListeningSink: Sendable {
    func send(_ sample: ListeningSample)
    func cancel()
    func close()
}

/// Admission and cancellation share a lock. Never hold it across sink calls.
/// Only the serial worker touches packet state and the last pointer timestamp.
final class ListeningDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private let worker: DispatchQueue
    private let sink: any ListeningSink
    private var pending = 0
    private var stopped = false
    private var enabled = false

    private var interrupted = false
    private var lastPointer: UInt64?
    private var packets = Packets()

    init(worker: DispatchQueue, sink: any ListeningSink) {
        self.worker = worker
        self.sink = sink
    }

    func enable() { lock.withLock { enabled = true } }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        lock.unlock()
        sink.cancel()
        worker.async { [self] in
            packets = Packets()
            sink.close()
        }
    }

    func enqueue(_ sample: ListeningSample) {
        lock.withLock {
            guard enabled, !stopped else { return }
            // Bound retained audio and worker jobs even if the core stalls.
            if case .pcm(_, let data) = sample {
                guard !data.isEmpty, data.count <= 4096, pending < 16 else {
                    interrupted = true
                    return
                }
            }
            guard pending < 16 else { return }
            let reset = interrupted
            interrupted = false
            pending += 1
            worker.async { [self] in
                defer { lock.withLock { pending -= 1 } }
                guard active else { return }
                if reset { packets.discardPartial() }
                switch sample {
                case .pointer(let time, let point):
                    guard point.x.isFinite, point.y.isFinite,
                          lastPointer.map({ time > $0 }) ?? true else { return }
                    lastPointer = time
                    deliver(sample)
                case .pcm(let time, let data):
                    packets.append(time, data, emit: deliver)
                }
            }
        }
    }

    private var active: Bool { lock.withLock { !stopped } }

    private func deliver(_ sample: ListeningSample) {
        if active { sink.send(sample) }
    }
}

private struct Packets {
    // Normalized mono 16 kHz. Time identifies the first sample, never arrival.
    private static let step: UInt64 = 62_500
    private var next: UInt64?
    private var partial: [Int16] = []

    mutating func discardPartial() { partial.removeAll() }

    mutating func append(_ time: UInt64, _ data: [Int16], emit: (ListeningSample) -> Void) {
        let duration = UInt64(data.count) * Self.step
        guard time <= UInt64.max - duration else { discardPartial(); return }
        if let next {
            guard time >= next else { return }
            if time != next { discardPartial() }
        }
        next = time + duration
        var start = time - UInt64(partial.count) * Self.step
        partial.append(contentsOf: data)
        var offset = 0
        while partial.count - offset >= 320 {
            emit(.pcm(start, Array(partial[offset..<(offset + 320)])))
            start += 320 * Self.step
            offset += 320
        }
        partial.removeFirst(offset)
    }
}
