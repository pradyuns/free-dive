import Foundation

/// Single producer on the listening worker. Append complete 20 ms mono 16 kHz
/// packets in order. Release only after the last packet has been delivered.
/// Cancellation (including from another thread) always invalidates the result.
package final class SpeechPackets: @unchecked Sendable {
    package enum Failure: Error { case invalid, cancelled, overflow, unavailable }
    private enum State { case open, released, cancelled }
    private let lock = NSLock()
    private var state = State.open
    private var failure: Failure?
    private var previous: UInt64?
    private var count = 0
    private var claimed = false
    private typealias Stream = AsyncThrowingStream<[Int16], Error>
    private let channel: (stream: Stream, continuation: Stream.Continuation)

    package init() { channel = Stream.makeStream(bufferingPolicy: .bufferingOldest(32)) }

    // A finite offline snapshot has no concurrent consumer during replay.
    // Keep the live producer's overflow policy unchanged.
    package init(snapshot: [[Int16]]) throws {
        guard (1...1000).contains(snapshot.count) else { throw Failure.invalid }
        channel = Stream.makeStream(bufferingPolicy: .bufferingOldest(snapshot.count))
        for (index, samples) in snapshot.enumerated() {
            try append(startNs: UInt64(index) * 20_000_000, samples: samples)
        }
        try release(expectedSamples: snapshot.count * 320)
    }

    #if SPEECH_PACKET_CHECKS
    package var testPackets: AsyncThrowingStream<[Int16], Error> { channel.stream }
    #endif
    package var released: Bool { lock.withLock { state == .released } }

    fileprivate func claim() throws {
        try lock.withLock {
            if let failure { throw failure }
            guard !claimed else { throw Failure.invalid }
            claimed = true
        }
    }

    package func append(startNs: UInt64, samples: [Int16]) throws {
        try lock.withLock {
            guard state == .open, samples.count == 320, count < 1000,
                  startNs <= UInt64.max - 20_000_000 else { throw invalidate(.invalid) }
            // ListeningDelivery slews by at most 8 ns per sample of the prior
            // callback. Between packet starts we can cross its entire 4096
            // samples plus up to 319 more, still under one sample period.
            if let previous {
                let tolerance: UInt64 = (4096 + 319) * 8
                guard startNs > previous,
                      ((20_000_000 - tolerance)...(20_000_000 + tolerance)).contains(startNs - previous)
                else { throw invalidate(.invalid) }
            }
            guard case .enqueued = channel.continuation.yield(samples)
            else { throw invalidate(.overflow) }
            previous = startNs
            count += 1
        }
    }

    /// Count from the independent source timeline, including explicit final
    /// packet padding. Never derive this from successfully delivered packets.
    package func release(expectedSamples: Int) throws {
        try lock.withLock {
            guard state == .open, count > 0, count * 320 == expectedSamples else { throw invalidate(.invalid) }
            state = .released
            channel.continuation.finish()
        }
    }

    package func cancel() {
        lock.withLock { _ = invalidate(.cancelled) }
    }

    private func invalidate(_ failure: Failure) -> Failure {
        state = .cancelled
        self.failure = self.failure ?? failure
        channel.continuation.finish(throwing: failure)
        return failure
    }
}

#if compiler(>=6.2)
import Speech
import AVFoundation

@available(macOS 26.0, *)
extension SpeechPackets {
    /// Start before feeding audio. No partial transcript escapes this turn.
    /// Use only host-approved non-sensitive hints. The caller still owns
    /// cancellation, turn freshness, intent checks and dispatch authorization.
    package func transcript(locale: Locale, hints: [String]) async throws -> String {
        try claim()
        return try await withTaskCancellationHandler {
            defer { cancel() }
            guard await DictationTranscriber.installedLocales.contains(where: {
                $0.identifier(.bcp47) == locale.identifier(.bcp47)
            }), let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                           sampleRate: 16_000, channels: 1, interleaved: false)
            else { throw Failure.unavailable }
            var preset = DictationTranscriber.Preset.phrase
            preset.reportingOptions.remove(.volatileResults)
            let transcriber = DictationTranscriber(locale: locale, preset: preset)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            do {
                if !hints.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings = [.general: hints]
                    try await analyzer.setContext(context)
                }
                try await analyzer.prepareToAnalyze(in: format)
                try Task.checkCancellation()
                let audio = channel.stream.map { samples -> AnalyzerInput in
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320)
                    else { throw Failure.unavailable }
                    buffer.frameLength = 320
                    samples.withUnsafeBufferPointer {
                        buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: 320)
                    }
                    return AnalyzerInput(buffer: buffer)
                }
                async let text = Self.collect(transcriber)
                guard let end = try await analyzer.analyzeSequence(audio), released
                else { throw Failure.cancelled }
                try await analyzer.finalizeAndFinish(through: end)
                let result = try await text
                try Task.checkCancellation()
                guard released else { throw Failure.cancelled }
                return result
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            self.cancel()
        }
    }

    private static func collect(_ transcriber: DictationTranscriber) async throws -> String {
        // The phrase preset can deliver its only segment with isFinal false.
        // Use the complete nonvolatile stream only after successful finalization.
        // Reject multiple segments rather than accidentally keeping a prefix.
        var phrase: String?
        for try await result in transcriber.results {
            guard phrase == nil else { throw Failure.invalid }
            phrase = String(result.text.characters)
        }
        guard let phrase, !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw Failure.invalid }
        return phrase
    }
}
#endif
