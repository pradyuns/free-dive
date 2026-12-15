import AVFoundation
import FreeDiveMacCore
import Speech

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(_ ns: UInt64) -> Double { Double(ns) / 1_000_000 }

@MainActor
struct Clip {
    let url: URL
    let chunks: [(end: UInt64, pcm: AVAudioPCMBuffer)]
    let speechEnd: UInt64
    let decodeMs: Double

    init(_ text: String, directory: URL, index: Int) throws {
        url = directory.appendingPathComponent("\(index).aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", url.path, text]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { throw Failure("say failed") }

        let start = now()
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount == 1 else { throw Failure("expected mono AIFF") }
        let capacity = AVAudioFrameCount(format.sampleRate * 0.02)
        var endpoint = SpeechEndpointer(startNs: 0)
        var buffers: [(UInt64, AVAudioPCMBuffer)] = []
        var previous: UInt64 = 0
        while file.framePosition < file.length {
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
            else { throw Failure("PCM allocation failed") }
            try file.read(into: pcm)
            guard let samples = pcm.floatChannelData?[0], pcm.frameLength > 0
            else { throw Failure("invalid PCM") }
            let sum = UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength))
                .reduce(Float.zero) { $0 + $1 * $1 }
            let end = UInt64(Double(file.framePosition) * 1e9 / format.sampleRate)
            endpoint.push(rms: sqrt(sum / Float(pcm.frameLength)), startNs: previous, endNs: end)
            buffers.append((end, pcm))
            previous = end
        }
        guard let voiced = endpoint.speechEndNs else { throw Failure("no speech detected") }
        speechEnd = voiced
        chunks = buffers
        decodeMs = ms(now() - start)
    }

    // Absolute deadlines prevent accumulated sleep drift. Report scheduler stalls.
    func pace(from start: UInt64, append: (AVAudioPCMBuffer) -> Void) async throws -> Double {
        var worst: UInt64 = 0
        for chunk in chunks {
            let deadline = start + chunk.end
            let current = now()
            if current < deadline { try await Task.sleep(nanoseconds: deadline - current) }
            let delivered = now()
            if delivered > deadline { worst = max(worst, delivered - deadline) }
            append(chunk.pcm)
        }
        return ms(worst)
    }
}

struct Final {
    let text: String
    let start: UInt64
    let speechEnd: UInt64?
    let received: UInt64
    let maxLateMs: Double?
}

@MainActor
func authorizedRecognizer() throws -> SFSpeechRecognizer {
    let status = SFSpeechRecognizer.authorizationStatus()
    guard status == .authorized else {
        let reason = status == .notDetermined ? "notDetermined" : status == .denied ? "denied" : "restricted"
        throw Failure("SFSpeechRecognizer.authorizationStatus = \(reason) (\(status.rawValue)). No permission requested.")
    }
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
          recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
        throw Failure("en-US on-device Apple Speech unavailable")
    }
    return recognizer
}

@MainActor
func recognize(_ clip: Clip, using recognizer: SFSpeechRecognizer, paced: Bool) async throws -> Final {
    let stream = SFSpeechAudioBufferRecognitionRequest()
    let request: SFSpeechRecognitionRequest = paced ? stream : SFSpeechURLRecognitionRequest(url: clip.url)
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = false
    let (results, continuation) = AsyncThrowingStream<String, Error>.makeStream()
    let start = now()
    let task = recognizer.recognitionTask(with: request) { result, error in
        if let error {
            continuation.finish(throwing: error)
        } else if let result, result.isFinal {
            continuation.yield(result.bestTranscription.formattedString)
            continuation.finish()
        }
    }
    let timeout = Task {
        try await Task.sleep(for: .seconds(20))
        continuation.finish(throwing: Failure("Apple Speech timed out"))
    }
    defer {
        timeout.cancel()
        task.cancel()
    }
    var maxLateMs: Double?
    if paced {
        maxLateMs = try await clip.pace(from: start) { stream.append($0) }
        stream.endAudio()
    }
    for try await text in results {
        return Final(text: text, start: start, speechEnd: paced ? start + clip.speechEnd : nil,
                     received: now(), maxLateMs: maxLateMs)
    }
    throw Failure("no final transcript")
}

@MainActor
struct DictationClip {
    let samples: [Int16]
    let endNs: UInt64
    let captureCount: Int
    let decodeMs: Double

    init(_ text: String, directory: URL, index: Int) throws {
        let url = directory.appendingPathComponent("\(index).wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", url.path, "--data-format=LEI16@16000", text]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { throw Failure("say failed") }

        let start = now()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { throw Failure("expected 16 kHz mono PCM") }
        try file.read(into: buffer)
        let pcm = UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength))
        guard let last = pcm.lastIndex(where: { $0.magnitude > 330 }) else { throw Failure("silent fixture") }
        // Match PacedSpeech's leading silence, endpoint and explicit release tail.
        var data = [Int16](repeating: 0, count: 3200) + Array(pcm[...last])
        endNs = UInt64(data.count) * 62_500
        data += [Int16](repeating: 0, count: (320 - data.count % 320) % 320)
        captureCount = data.count
        data += [Int16](repeating: 0, count: 2240)
        samples = data
        decodeMs = ms(now() - start)
    }

    func recognize(flushPadding: Bool) async throws -> Final {
        #if compiler(>=6.2)
        guard #available(macOS 26, *) else { throw SpeechPackets.Failure.unavailable }
        let packets = SpeechPackets()
        let recognition = Task {
            try await packets.transcript(locale: Locale(identifier: "en-US"), hints: [])
        }
        let start = now()
        var worst: UInt64 = 0
        do {
            for offset in stride(from: 0, to: samples.count, by: 320) {
                let stamp = UInt64(offset) * 62_500
                // All source packets retain their original deadlines. Only
                // synthetic post-release zeros can be delivered immediately.
                let due = flushPadding ? min(offset + 320, captureCount) : offset + 320
                let deadline = start + UInt64(due) * 62_500
                let time = now()
                if time < deadline { try await Task.sleep(nanoseconds: deadline - time) }
                try packets.append(startNs: stamp, samples: Array(samples[offset..<(offset + 320)]))
                worst = max(worst, now() - deadline)
            }
            try packets.release(expectedSamples: samples.count)
            let text = try await recognition.value
            return Final(text: text, start: start, speechEnd: start + endNs,
                         received: now(), maxLateMs: ms(worst))
        } catch {
            packets.cancel()
            recognition.cancel()
            _ = await recognition.result
            throw error
        }
        #else
        throw Failure("dictation requires Swift 6.2+")
        #endif
    }
}
