import Foundation

@MainActor
func checkMicrophoneEndpoint() async throws {
    let quiet = [Int16](repeating: 0, count: 320)
    func tone(_ hz: Double, amplitude: Double = 4000) -> [Int16] {
        (0..<320).map { i in
            let angle = Double(i) * hz * 2 * Double.pi / 16000
            return Int16(amplitude * (sin(angle) + 0.3 * sin(2 * angle)))
        }
    }
    let voice = (0..<24).map { tone(140 + Double($0) * 2) }
    func silence(_ count: Int) -> [[Int16]] { Array(repeating: quiet, count: count) }
    func firstStop(_ frames: [[Int16]]) -> Int? {
        var detector = MicrophoneEndpoint()
        for (i, frame) in frames.enumerated() {
            if detector.push(frame, startNs: UInt64(i) * 20_000_000) { return i + 1 }
        }
        return nil
    }
    var seed: UInt32 = 17
    let noise = (0..<80).map { _ in
        (0..<320).map { _ -> Int16 in
            seed = seed &* 1664525 &+ 1013904223
            return Int16(seed >> 19) - 4096
        }
    }
    var tap = quiet
    tap[120] = .max
    for frames in [silence(450), [tap], noise, Array(repeating: tone(150), count: 80),
                   Array(voice.prefix(6))] {
        guard firstStop(frames + silence(100)) == nil else { throw Failure("False speech onset") }
    }
    // Start immediately, pause for 1.5 s, resume softly below core onset,
    // then wait for the full quiet interval after the final packet.
    let utterance = voice + silence(75) + [tone(180, amplitude: 300)] + voice
    guard firstStop(utterance + silence(100)) == utterance.count + 80,
          firstStop(voice + silence(79) + [tone(180, amplitude: 300)] + silence(79)) == nil,
          firstStop(silence(420) + voice + silence(80)) == 524
    else { throw Failure("Auto-Finish cut off speech or missed the endpoint") }

    var calls = 0
    let cancelled = EndpointNotification { calls += 1 }
    cancelled.cancel()
    cancelled.deliver()
    let active = EndpointNotification { calls += 1 }
    active.deliver()
    active.deliver()
    guard calls == 1 else { throw Failure("Endpoint callback cancellation or duplication") }

    let stopped = Microphone { calls += 1 }
    stopped.replay(voice[0], offset: 0)
    guard await stopped.failureReason() == nil else { throw Failure("Replay failed") }
    stopped.cancel()
    stopped.replay(voice[1], offset: 0) // Would be a duplicate timestamp if accepted.
    guard await stopped.failureReason() == nil, calls == 1 else {
        throw Failure("Cancelled microphone accepted late audio")
    }

    #if SPEECH_PACKET_CHECKS
    let mic = Microphone { calls += 1 }
    let pcm: [Int16] = (utterance + silence(85)).flatMap { $0 } + [0, 0, 0]
    var iterator = mic.testPackets.makeAsyncIterator()
    var received = [Int16]()
    for offset in stride(from: 0, to: pcm.count, by: 511) {
        let end = min(offset + 511, pcm.count)
        mic.replay(Array(pcm[offset..<end]), offset: offset)
        guard await mic.failureReason() == nil else { throw Failure("Endpoint replay fault") }
        while received.count + 320 <= end {
            guard let packet = try await iterator.next() else { throw Failure("Early release") }
            received += packet
        }
    }
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    mic.finish()
    while let packet = try await iterator.next() { received += packet }
    guard calls == 2, received == pcm + Array(repeating: 0, count: 317 + 7 * 320)
    else { throw Failure("Endpoint replay changed audio or notification count") }
    #endif
    print("Auto-Finish waveform, pause, onset and cancellation checks passed")
}
