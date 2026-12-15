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
