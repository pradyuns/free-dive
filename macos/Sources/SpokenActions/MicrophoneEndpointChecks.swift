import Foundation
#if SPEECH_PACKET_CHECKS
import CoreMedia
import FreeDiveMacCore
#endif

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
    try await checkReleaseTail()
    #endif
    print("Auto-Finish waveform, pause, onset and cancellation checks passed")
}

#if SPEECH_PACKET_CHECKS
@MainActor
private func checkReleaseTail() async throws {
    // A complete callback was waiting when Finish was pressed. Two more
    // callbacks reach the delegate queue while the source is stopping.
    // The release splits the second of those callbacks, halfway into sample
    // 799. Only complete samples 0...798 are inside the recording.
    let mic = Microphone()
    let original = (0..<1024).map { Int16($0 + 1) }
    mic.replay(Array(original[0..<511]), offset: 0)
    mic.finishForTesting(at: CMTime(value: 1599, timescale: 32_000)) {
        mic.replay(Array(original[511..<604]), offset: 511)
        mic.replay(Array(original[604..<924]), offset: 604)
        mic.replay(Array(original[924..<1024]), offset: 924)
    }
    mic.finish()
    var received = [Int16]()
    for try await packet in mic.testPackets { received += packet }
    guard received == Array(original.prefix(799)) + Array(repeating: 0, count: 161 + 7 * 320)
    else { throw Failure("Release dropped queued speech or retained post-release audio") }

    let interrupted = Microphone()
    interrupted.replay(Array(original.prefix(100)), offset: 0)
    interrupted.finishForTesting(at: CMTime(value: 900, timescale: 16_000)) {
        interrupted.replay(Array(original[100..<900]), offset: 100)
        interrupted.cancel()
    }
    do {
        for try await _ in interrupted.testPackets {}
        throw Failure("Cancellation during shutdown produced a successful release")
    } catch SpeechPackets.Failure.cancelled {}

    // A timestamp discontinuity in the last callback invalidates the prefix.
    for offset in [620, 900] {
        let broken = Microphone()
        broken.replay(Array(original.prefix(511)), offset: 0)
        broken.finishForTesting(at: CMTime(value: 799, timescale: 16_000)) {
            broken.replay(Array(original[offset...]), offset: offset)
        }
        do {
            for try await _ in broken.testPackets {}
            throw Failure("Released a known truncated turn")
        } catch SpeechPackets.Failure.cancelled {}
        guard await broken.failureReason() == .gap else { throw Failure("Lost the tail gap diagnosis") }
    }

    // A stopped source may never send another callback. Don't mistake a
    // prefix followed by an extended device stall for a complete turn.
    let stalled = Microphone()
    stalled.replay(Array(original.prefix(511)), offset: 0)
    stalled.finishForTesting(at: CMTime(value: 511 + 5120, timescale: 16_000)) {}
    do {
        for try await _ in stalled.testPackets {}
        throw Failure("Released stale audio after a source stall")
    } catch SpeechPackets.Failure.cancelled {}
    guard await stalled.failureReason() == .gap else { throw Failure("Lost the source stall diagnosis") }
}
#endif
