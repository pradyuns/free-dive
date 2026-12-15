import CoreAudio
import Foundation

/// Owned, frame-interleaved Float32 PCM. Position is the independent source
/// sample counter. Host ticks measure the first frame, never callback arrival.
package struct ListeningPCM {
    package let rate: Int
    package let channels: Int
    package let position: Int64
    package let ticks: UInt64
    package let samples: [Float]

    package init(rate: Int, channels: Int, position: Int64, ticks: UInt64, samples: [Float]) {
        self.rate = rate
        self.channels = channels
        self.position = position
        self.ticks = ticks
        self.samples = samples
    }
}

/// One instance per registration, confined to a serial worker outside render.
/// Pass the registration's onFailure to stop delivery synchronously on error.
/// Both append and stop are worker-only, even when the source stops elsewhere.
/// Stop discards lookahead. Never flush fabricated silence into a new session.
package final class ListeningPCMConverter {
    private static let radius = 48
    private let rate: Int
    private let channels: Int
    private let receive: AudioReceiver
    private let onFailure: @Sendable (ListeningFailure) -> Void
    private let filters: [[Double]]
    private var nextPosition: Int64?
    private var lastTicks: UInt64?
    private var expectedTicks: UInt64?
    private var stopped = false

    // Source coordinates relative to the incoming chunk in 1/160 frame
    // units. 441/160 and 480/160 are exact, even over long sessions.
    private var phase = 0
    private var history = [Double](repeating: 0, count: radius * 2)
    private struct Anchor {
        var start: Int
        let ticks: UInt64
    }
    private var anchors: [Anchor] = []

    package init(rate: Int, channels: Int,
                 onFailure: @escaping @Sendable (ListeningFailure) -> Void = { _ in },
                 receive: @escaping AudioReceiver) throws(ListeningFailure) {
        guard (rate == 44_100 || rate == 48_000), (1...2).contains(channels) else { throw .invalid }
        self.rate = rate
        self.channels = channels
        self.receive = receive
        self.onFailure = onFailure
        filters = (0..<(rate == 48_000 ? 1 : 160)).map { Self.filter(rate, $0) }
    }

    // Blackman-windowed sinc, 7 kHz cutoff. Normalize each fractional
    // delay for unity DC gain. Centering costs 48 input frames of lookahead
    // (~1.1 ms), without shifting sample zero or introducing priming PCM.
    private static func filter(_ rate: Int, _ fraction: Int) -> [Double] {
        let scale = 14_000 / Double(rate)
        let taps = (-radius...radius).map { index -> Double in
            let x = Double(index) - Double(fraction) / 160
            let angle = Double.pi * x / Double(radius)
            let window = 0.42 + 0.5 * cos(angle) + 0.08 * cos(2 * angle)
            return x == 0 ? scale : window * sin(.pi * scale * x) / (.pi * x)
        }
        let sum = taps.reduce(0, +)
        return taps.map { $0 / sum }
    }

    package func stop() {
        stopped = true
        history.removeAll()
        anchors.removeAll()
    }

    package func append(_ input: ListeningPCM) throws(ListeningFailure) {
        guard !stopped else { throw .cancelled }
        do { try convert(input) }
        catch {
            stop()
            onFailure(error)
            throw error
        }
    }

    private func convert(_ input: ListeningPCM) throws(ListeningFailure) {
        guard input.rate == rate, input.channels == channels, !input.samples.isEmpty,
              input.samples.count.isMultiple(of: channels) else { throw .invalid }
        let count = input.samples.count / channels
        guard count <= 4096 else { throw .overflow }
        guard input.position >= 0, input.position <= Int64.max - Int64(count),
              nextPosition == nil || nextPosition == input.position else { throw .discontinuity }
        let duration = AudioConvertNanosToHostTime(UInt64(count) * 1_000_000_000 / UInt64(rate))
        guard input.ticks < UInt64.max - duration,
              lastTicks.map({ input.ticks > $0 }) ?? true else { throw .clock }
        // Reject gross jumps even on tiny chunks with no output center.
        // Leave jitter and accumulated drift to the existing delivery policy.
        if let expectedTicks {
            let delta = max(input.ticks, expectedTicks) - min(input.ticks, expectedTicks)
            guard delta <= AudioConvertNanosToHostTime(1_000_000) else { throw .clock }
        }
        expectedTicks = input.ticks + duration
        guard input.samples.allSatisfy(\.isFinite) else { throw .invalid }
        nextPosition = input.position + Int64(count)
        lastTicks = input.ticks

        for i in stride(from: 0, to: input.samples.count, by: channels) {
            let left = Double(input.samples[i])
            history.append(channels == 1 ? left : (left + Double(input.samples[i + 1])) / 2)
        }
        anchors.append(Anchor(start: 0, ticks: input.ticks))
        // Keep the original measurement for centers delayed across callbacks.
        // Split at chunk boundaries so drift remains visible to ListeningDelivery.
        let limit = (count - Self.radius) * 160
        var index = 0
        while phase < limit {
            while index + 1 < anchors.count && anchors[index + 1].start * 160 <= phase {
                index += 1
            }
            let anchor = anchors[index]
            let end = index + 1 < anchors.count ? min(limit, anchors[index + 1].start * 160) : limit
            let nanos = UInt64(phase - anchor.start * 160) * 1_000_000_000 / UInt64(rate * 160)
            let stamp = anchor.ticks + AudioConvertNanosToHostTime(nanos)
            var output: [Int16] = []
            while phase < end {
                let offset = phase + Self.radius * 160
                let taps = filters[offset % 160]
                let start = offset / 160
                var sample = 0.0
                for j in taps.indices { sample += history[start + j] * taps[j] }
                output.append(Int16(max(-32768, min(32767, (sample * 32768).rounded()))))
                phase += rate / 100
            }
            receive(stamp, output)
            guard !stopped else { return }
        }
        phase -= count * 160
        history.removeFirst(count)
        anchors.removeFirst(index)
        for i in anchors.indices { anchors[i].start -= count }
    }
}
