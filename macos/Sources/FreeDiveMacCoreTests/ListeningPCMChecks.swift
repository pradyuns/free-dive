import CoreAudio
import Foundation
import FreeDiveMacCore

func checkListeningPCM() throws {
    for rate in [44_100, 48_000] {
        func tone(_ frequency: Double, stereo: Bool) -> [Float] {
            var samples: [Float] = []
            for i in 0..<(rate + 48) {
                let value = Float(sin(2 * .pi * frequency * Double(i) / Double(rate)))
                samples.append(stereo ? value : value / 2)
                if stereo { samples.append(0) }
            }
            return samples
        }

        func run(_ samples: [Float], channels: Int, sizes: [Int]) throws -> [Int16] {
            let result = Box<[Int16]>([])
            let converter = try ListeningPCMConverter(rate: rate, channels: channels) { ticks, pcm in
                result.update { data in
                    let expected = 1_000_000_000 + Int64(data.count) * 62_500
                    precondition(abs(Int64(AudioConvertHostTimeToNanos(ticks)) - expected) <= 100)
                    precondition(!pcm.isEmpty && pcm.count <= 4096)
                    data.append(contentsOf: pcm)
                }
            }
            var position = 0, i = 0
            while position < samples.count / channels {
                let end = min(position + sizes[i % sizes.count], samples.count / channels)
                let ns = 1_000_000_000 + UInt64(position) * 1_000_000_000 / UInt64(rate)
                try converter.append(ListeningPCM(rate: rate, channels: channels, position: Int64(position + 17),
                                                  ticks: AudioConvertNanosToHostTime(ns),
                                                  samples: Array(samples[(position * channels)..<(end * channels)])))
                position = end
                i += 1
            }
            converter.stop()
            precondition(result.current.count == 16_000)
            return result.current
        }

        if ProcessInfo.processInfo.environment["BENCH_LISTENING_PCM"] == "1" {
            let chunk = Array(tone(997, stereo: true).prefix(rate / 50 * 2))
            let count = Box(0)
            let converter = try ListeningPCMConverter(rate: rate, channels: 2) { _, data in
                count.update { $0 += data.count }
            }
            let elapsed = try ContinuousClock().measure {
                for i in 0..<3000 {
                    try converter.append(ListeningPCM(rate: rate, channels: 2, position: Int64(i * rate / 50),
                                                      ticks: AudioConvertNanosToHostTime(UInt64(i) * 20_000_000),
                                                      samples: chunk))
                }
            }
            print("Converted 60 s stereo", rate, "Hz in", elapsed, "yielding", count.current, "samples")
        }

        let mono = try run(tone(997, stereo: false), channels: 1, sizes: [4096])
        let stereo = try run(tone(997, stereo: true), channels: 2, sizes: [1, 2, 7, 31, 511, 1024, 53])
        precondition(mono == stereo)
        // Skip startup and measure whole cycles of the output (including
        // folded tones) relative to the half-scale input sine's mean power.
        for (hz, bounds) in [(6500.0, -1.7 ... -0.8), (7000, -6.3 ... -5.7),
                             (8100, -Double.infinity ... -45), (8500, -Double.infinity ... -64)] {
            let pcm = try run(tone(hz, stereo: false), channels: 1, sizes: [257]).dropFirst(160)
            let power = pcm.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(pcm.count)
            let db = 10 * log10(power / (16384 * 16384 / 2))
            precondition(bounds.contains(db), "\(rate) Hz input at \(hz) Hz measured \(db) dB")
        }
        let rejected = try run(tone(12_000, stereo: false), channels: 1, sizes: [257])
        for i in 32..<mono.count {
            let expected = 16384 * sin(2 * .pi * 997 * Double(i) / 16000)
            precondition(abs(Double(mono[i]) - expected) < 4 && abs(Int(rejected[i])) < 8)
        }
    }

    func block(_ position: Int64, rate: Int = 48_000, channels: Int = 1,
               ticks: UInt64 = AudioConvertNanosToHostTime(1_000_000), samples: [Float] = [0]) -> ListeningPCM {
        ListeningPCM(rate: rate, channels: channels, position: position, ticks: ticks, samples: samples)
    }
    // Stop with a full lookahead of nonzero PCM. The next registration
    // starts at its own sample zero, even when it reuses the source clock.
    let old = try ListeningPCMConverter(rate: 48_000, channels: 1) { _, _ in fatalError() }
    try old.append(block(0, ticks: 0, samples: Array(repeating: 1, count: 48)))
    old.stop()
    do { try old.append(block(48)); fatalError() } catch { precondition(error == .cancelled) }
    let fresh = Box<[Int16]>([])
    let next = try ListeningPCMConverter(rate: 48_000, channels: 1) { ticks, pcm in
        precondition(ticks == 0)
        fresh.update { $0 += pcm }
    }
    try next.append(block(0, ticks: 0, samples: Array(repeating: 0, count: 49)))
    precondition(fresh.current == [0])

    for bad in [block(47), block(49), block(0), block(48, rate: 44_100), block(48, channels: 2),
                block(48, ticks: 0), block(48, ticks: AudioConvertNanosToHostTime(4_000_000)),
                block(48, ticks: .max), block(48, samples: []),
                block(48, samples: [.nan]), block(48, samples: [.infinity]),
                block(48, samples: Array(repeating: 0, count: 4097))] {
        let converter = try ListeningPCMConverter(rate: 48_000, channels: 1) { _, _ in fatalError() }
        try converter.append(block(0, ticks: 0, samples: Array(repeating: 1, count: 48)))
        do { try converter.append(bad); fatalError() } catch {}
        do { try converter.append(block(48)); fatalError() } catch { precondition(error == .cancelled) }
    }
}
