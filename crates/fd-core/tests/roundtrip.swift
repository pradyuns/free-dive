import Foundation

// Synthetic data only. No screen, microphone, input, credentials or provider.
final class Probe {
    var calls = 0
    var decision: Int32 = FD_DENY
    var cancel = false
    var handle: OpaquePointer?
}

func run(_ json: String, expected: Int32, calls: Int = 0, decision: Int32 = FD_DENY,
         cancel: Bool = false, generation: UInt64 = 7, frame: UInt64 = 5) {
    let probe = Probe()
    probe.decision = decision
    probe.cancel = cancel
    let context = Unmanaged.passUnretained(probe).toOpaque()
    let handle = fd_mock_open(FD_ABI_VERSION, 7)!
    probe.handle = handle
    defer { fd_mock_close(handle) }
    let jpeg: [UInt8] = [255, 216, 255, 217]
    jpeg.withUnsafeBufferPointer { bytes in
        let snapshot = FDFrame(generation: 7, frame_id: 5, monotonic_ns: 100,
                               owner_pid: 999, window_id: 101, jpeg: bytes.baseAddress, length: bytes.count)
        precondition(fd_mock_frame(handle, snapshot) == FD_OK)
        precondition(fd_mock_frame(handle, snapshot) == FD_STALE)
    }
    let audio = [Int16](repeating: 0, count: 320)
    audio.withUnsafeBufferPointer { samples in
        precondition(fd_mock_pcm(handle, 7, 100, samples.baseAddress, 319) == FD_INVALID)
        precondition(fd_mock_pcm(handle, 7, 100, samples.baseAddress, 320) == FD_OK)
    }
    precondition(fd_mock_pointer(handle, 7, 100, 42, 12) == FD_OK)
    precondition(fd_mock_pointer(handle, 7, 99, 42, 12) == FD_STALE)
    precondition(fd_mock_pointer(handle, 7, 101, .nan, 12) == FD_INVALID)
    Array(json.utf8).withUnsafeBufferPointer { bytes in
        let result = fd_mock_tool(handle, generation, frame, bytes.baseAddress, bytes.count, { ctx, effect in
            let probe = Unmanaged<Probe>.fromOpaque(ctx!).takeUnretainedValue()
            precondition(effect.generation == 7 && effect.frame_id == 5 && effect.revision == 1)
            precondition(effect.kind == FD_SEND && effect.window_id == 101)
            probe.calls += 1
            if probe.cancel { fd_mock_cancel(probe.handle) }
            return probe.decision
        }, context)
        precondition(result == expected, "unexpected result \(result), expected \(expected)")
        if calls > 0 {
            precondition(fd_mock_tool(handle, generation, frame, bytes.baseAddress, bytes.count,
                                      nil, nil) == (cancel ? FD_CANCELLED : FD_STALE))
        }
    }
    precondition(probe.calls == calls)
}

precondition(fd_mock_open(FD_ABI_VERSION + 1, 7) == nil)
let click = #"{"kind":"click","at":{"x":42,"y":12},"button":"left","count":1}"#
run(click, expected: FD_OK, calls: 1, decision: FD_APPROVE)
run(click, expected: FD_DENIED, calls: 1)
run(click, expected: FD_DENIED, calls: 1, decision: 99)
run(click, expected: FD_CANCELLED, calls: 1, decision: FD_APPROVE, cancel: true)
run(click, expected: FD_STALE, generation: 6)
run(click, expected: FD_STALE, frame: 4)
run(click.replacingOccurrences(of: "42", with: "1512"), expected: FD_INVALID)
run(click.replacingOccurrences(of: "42", with: #"42,"approved":true"#), expected: FD_INVALID)
run(String(click.dropLast()) + #","approval_token":"model"}"#, expected: FD_INVALID)
run(#"{"kind":"approve"}"#, expected: FD_INVALID)


func checkRevocation() {
    let handle = fd_mock_open(FD_ABI_VERSION, 7)!
    defer { fd_mock_close(handle) }
    func frame(_ id: UInt64, _ ns: UInt64, window: UInt64 = 101) -> Int32 {
        [UInt8(255), 216, 255, 217].withUnsafeBufferPointer { bytes in
            fd_mock_frame(handle, FDFrame(generation: 7, frame_id: id, monotonic_ns: ns,
                owner_pid: 999, window_id: window, jpeg: bytes.baseAddress, length: bytes.count))
        }
    }
    func submit(_ id: UInt64) -> Int32 {
        Array(click.utf8).withUnsafeBufferPointer { bytes in
            fd_mock_tool(handle, 7, id, bytes.baseAddress, bytes.count, nil, nil)
        }
    }
    precondition(frame(1, 100) == FD_OK)
    precondition(frame(2, 99) == FD_STALE)
    precondition(submit(1) == FD_STALE, "New invalid frame left prior action usable")
    precondition(frame(3, 200) == FD_OK)
    precondition(submit(3) == FD_DENIED)
    precondition(submit(3) == FD_STALE)
    precondition(frame(4, 300) == FD_OK)
    precondition(frame(5, 400, window: 102) == FD_STALE)
    precondition(submit(4) == FD_CANCELLED)
    precondition(frame(6, 500) == FD_CANCELLED)
}

checkRevocation()
print("Swift → libfd_core → mock executor checks passed")
