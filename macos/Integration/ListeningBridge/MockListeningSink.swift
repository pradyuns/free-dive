import Foundation
import FreeDiveMacCore

/// Owns one draft fd-core mock session. Never exposes its borrowed C handle.
public final class MockListeningSink: ListeningSink, @unchecked Sendable {
    private let generation: UInt64
    // send and close serialize here. Cancellation takes only state, which
    // protects handle and cancelled and is never held across sample delivery.
    private let worker = NSLock()
    private let state = NSLock()
    private var handle: OpaquePointer?
    private var cancelled = false

    public init(generation: UInt64) throws(ListeningFailure) {
        guard generation != 0 else { throw .invalid }
        guard let opened = fd_mock_open(FD_ABI_VERSION, generation) else { throw .internalError }
        self.generation = generation
        handle = opened
    }

    public func send(_ sample: ListeningSample) throws(ListeningFailure) {
        worker.lock()
        defer { worker.unlock() }
        guard let current = state.withLock({ cancelled ? nil : handle }) else { throw .cancelled }
        let status: Int32
        switch sample {
        case let .pcm(time, samples):
            status = samples.withUnsafeBufferPointer {
                fd_mock_pcm(current, generation, time, $0.baseAddress, $0.count)
            }
        case let .pointer(time, point):
            status = fd_mock_pointer(current, generation, time, point.x, point.y)
        }
        try Self.check(status)
    }

    static func check(_ status: Int32) throws(ListeningFailure) {
        switch status {
        case FD_OK: return
        case FD_INVALID: throw .invalid
        case FD_STALE: throw .stale
        case FD_DENIED: throw .denied
        case FD_CANCELLED: throw .cancelled
        case FD_BUSY: throw .busy
        default: throw .internalError
        }
    }

    public func cancel() {
        state.withLock {
            guard let handle, !cancelled else { return }
            cancelled = true
            fd_mock_cancel(handle)
        }
    }

    #if BRIDGE_CHECKS
    // Probe the still-open C session on the serial worker before close can cancel it.
    func verifyCoreCancellation() {
        worker.withLock {
            guard let current = state.withLock({ handle }) else { fatalError("Already closed") }
            precondition(fd_mock_pointer(current, generation, 1_000_000_000, 0, 0) == FD_CANCELLED)
        }
    }
    #endif

    public func close() {
        worker.withLock {
            cancel()
            let retired = state.withLock {
                defer { handle = nil }
                return handle
            }
            if let retired { fd_mock_close(retired) }
        }
    }

    deinit { close() }
}
