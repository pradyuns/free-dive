import AVFoundation
import FreeDiveMacCore

/// Configuration, sample delivery and teardown share a serial queue. No audio files.
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "FreeDive.microphone")
    private let session = AVCaptureSession()
    private let packets = SpeechPackets()
    private var tail = [Int16]()
    private var received = 0
    private var origin: CMTime?
    private var closed = false

    func start() async throws {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          let mic = AVCaptureDevice.default(for: .audio) else { throw Failure("No microphone") }
                    let input = try AVCaptureDeviceInput(device: mic)
                    let output = AVCaptureAudioDataOutput()
                    output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false]
                    guard self.session.canAddInput(input) else { throw Failure("Input unavailable") }
                    self.session.addInput(input)
                    guard self.session.canAddOutput(output) else { throw Failure("Output unavailable") }
                    self.session.addOutput(output)
                    output.setSampleBufferDelegate(self, queue: self.queue)
                    self.session.startRunning()
                    guard self.session.isRunning else { throw Failure("Start failed") }
                    result.resume()
                } catch { result.resume(throwing: error) }
            }
        }
    }

    func recognize() async throws -> String {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            return try await packets.transcript(locale: Locale(identifier: "en-US"), hints: [])
        }
        #endif
        throw SpeechPackets.Failure.unavailable
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !closed else { return }
        let n = CMSampleBufferGetNumSamples(buffer)
        guard (1...8192).contains(n), let desc = CMSampleBufferGetFormatDescription(buffer),
              let fmt = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              fmt.mFormatID == kAudioFormatLinearPCM, fmt.mSampleRate == 16000,
              fmt.mChannelsPerFrame == 1, fmt.mBitsPerChannel == 16, fmt.mBytesPerFrame == 2,
              fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              fmt.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian) == 0,
              let data = CMSampleBufferGetDataBuffer(buffer), CMBlockBufferGetDataLength(data) == n * 2
        else { cancel(); return }
        var samples = [Int16](repeating: 0, count: n)
        let status = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: n * 2, destination: $0.baseAddress!)
        }
        guard status == noErr else { cancel(); return }
        consume(samples, at: CMSampleBufferGetPresentationTimeStamp(buffer))
    }

    private func consume(_ samples: [Int16], at time: CMTime) {
        if origin == nil { origin = time }
        guard let origin, time.isNumeric,
              abs(CMTimeSubtract(time, origin).seconds * 16000 - Double(received)) < 1,
              received + samples.count <= 19 * 16000 else { cancel(); return }
        received += samples.count
        tail += samples
        do {
            while tail.count >= 320 {
                try packets.append(startNs: UInt64(received - tail.count) * 62500, samples: Array(tail.prefix(320)))
                tail.removeFirst(320)
            }
        } catch { cancel() }
    }

    // Replay a source packet through the same queue without opening a device.
    func replay(_ samples: [Int16], offset: Int) {
        queue.async {
            guard !self.closed else { return }
            self.consume(samples, at: CMTime(value: Int64(offset), timescale: 16000))
        }
    }

    func finish() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.session.stopRunning()
            guard self.received > 0 else { self.packets.cancel(); return }
            let padded = ((self.received + 319) / 320 + 7) * 320
            var offset = self.received - self.tail.count
            do {
                while offset < padded {
                    let block = self.tail + [Int16](repeating: 0, count: 320 - self.tail.count)
                    try self.packets.append(startNs: UInt64(offset) * 62500, samples: block)
                    self.tail.removeAll()
                    offset += 320
                }
                try self.packets.release(expectedSamples: padded)
            } catch { self.packets.cancel() }
        }
    }

    func cancel() {
        packets.cancel()
        queue.async {
            self.closed = true
            self.tail.removeAll()
            if self.session.isRunning { self.session.stopRunning() }
        }
    }
}
