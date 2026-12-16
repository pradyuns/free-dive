import Foundation
import FreeDiveMacCore

@main struct Checks {
    static func main() async throws {
        let pcm = [Int16](repeating: 1, count: 320)
        // A lost tail can change "click Send ... later" into "click Send".
        // A closed or overflowed stream must never imply release.
        for fault in ["gap", "replay", "short", "cancel", "overflow", "empty", "double release", "truncated", "extra", "late cancel", "large skew"] {
            let turn = SpeechPackets()
            do {
                if fault != "empty" { try turn.append(startNs: 0, samples: pcm) }
                switch fault {
                case "truncated": try turn.release(expectedSamples: 640)
                case "extra": try turn.release(expectedSamples: 319)
                case "large skew": try turn.append(startNs: 20_062_500, samples: pcm)
                case "late cancel":
                    try turn.release(expectedSamples: 320)
                    turn.cancel()
                    try turn.release(expectedSamples: 320)
                case "gap": try turn.append(startNs: 40_000_000, samples: pcm)
                case "replay": try turn.append(startNs: 0, samples: pcm)
                case "short": try turn.append(startNs: 20_000_000, samples: Array(pcm.dropLast()))
                case "cancel": turn.cancel(); try turn.release(expectedSamples: 320)
                case "overflow":
                    for n in 1...100 { try turn.append(startNs: UInt64(n)*20_000_000, samples: pcm) }
                case "empty": try turn.release(expectedSamples: 320)
                default: try turn.release(expectedSamples: 320); try turn.release(expectedSamples: 320)
                }
                fatalError("accepted \(fault)")
            } catch is SpeechPackets.Failure {}
            do {
                try turn.release(expectedSamples: 320)
                fatalError("revived \(fault)")
            } catch is SpeechPackets.Failure {}
        }
        let turn = SpeechPackets()
        try turn.append(startNs: 0, samples: pcm)
        try turn.append(startNs: 20_000_001, samples: pcm)
        try turn.release(expectedSamples: 640)
        var count = 0
        for try await packet in turn.testPackets { precondition(packet == pcm); count += 1 }
        precondition(count == 2 && turn.released)
        turn.cancel()
        precondition(!turn.released)
        print("Speech packet checks passed")
        try await checkMicrophoneEndpoint()
    }
}
