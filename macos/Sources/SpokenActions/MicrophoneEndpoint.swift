import Foundation
import FreeDiveMacCore

/// One explicitly started turn. Only feed complete, accepted 20 ms packets,
/// never release padding. This is a conservative acoustic hint, not a transcript.
struct MicrophoneEndpoint {
    private var energy = SpeechEndpointer(startNs: 0)
    private var recentPeriods = [Int]()
    private var heardVoice = false
    private var quietFrames = 0

    mutating func push(_ pcm: [Int16], startNs: UInt64) -> Bool {
        let end = startNs + 20_000_000
        let sum = pcm.reduce(Float.zero) { $0 + Float($1) * Float($1) }
        let rms = sqrt(sum / 320) / 32768
        energy.push(rms: rms, startNs: startNs, endNs: end)

        // A steady hum or a burst of broadband noise can satisfy the core
        // energy onset alone. Require repeated periodic frames with changing
        // pitch within 600 ms. Ambiguous speech can still be finished by hand.
        if !heardVoice {
            recentPeriods.append(rms > 0.004 ? Self.period(pcm) : 0)
            if recentPeriods.count > 30 { recentPeriods.removeFirst() }
            let periods = recentPeriods.filter { $0 != 0 }.sorted()
            if energy.speechEndNs == end, periods.count >= 10,
               periods[periods.count - 3] * 100 >= periods[2] * 106 {
                heardVoice = true
            }
        }

        // Count even quiet consonants as activity. Ignore the core's
        // no-speech and maximum-duration stops. Pilot owns the deadline.
        quietFrames = rms < 0.004 ? quietFrames + 1 : 0
        return heardVoice && quietFrames >= 80
    }

    /// First strong positive autocorrelation peak in the 80–400 Hz
    /// voice range. Compare every fourth sample against a delayed copy.
    private static func period(_ pcm: [Int16]) -> Int {
        let mean = pcm.reduce(0) { $0 + Int($1) } / pcm.count
        let x = pcm.map { Float(Int($0) - mean) }
        var best: Float = 0.65
        var period = 0
        for lag in stride(from: 40, through: 200, by: 2) {
            var dot: Float = 0
            var power: Float = 0
            for i in stride(from: lag, to: x.count, by: 4) {
                let a = x[i], b = x[i - lag]
                dot += a * b
                power += a * a + b * b
            }
            let score = 2 * dot / max(1, power)
            if score > best {
                best = score
                period = lag
            } else if period != 0 && score < best - 0.05 {
                break
            }
        }
        return period
    }
}

/// Invalidate even an already queued main-thread notification on manual
/// Finish, cancellation or packet failure. Pilot separately checks the turn.
final class EndpointNotification: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@MainActor @Sendable () -> Void)?

    init(_ callback: @escaping @MainActor @Sendable () -> Void) {
        self.callback = callback
    }

    func cancel() { lock.withLock { callback = nil } }

    @MainActor func deliver() {
        let action = lock.withLock {
            defer { callback = nil }
            return callback
        }
        action?()
    }
}
