import AVFoundation
import FreeDiveMacCore

/// Configuration, sample delivery and teardown share a serial queue. No audio files.
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "FreeDive.microphone")
    private let session = AVCaptureSession()
    private let packets = SpeechPackets()
    private let notification: EndpointNotification?
    private var endpoint: MicrophoneEndpoint?

    init(onEndpoint: (@MainActor @Sendable () -> Void)? = nil) {
        notification = onEndpoint.map(EndpointNotification.init)
        endpoint = onEndpoint == nil ? nil : MicrophoneEndpoint()
        super.init()
    }

    #if SPEECH_PACKET_CHECKS
    var testPackets: AsyncThrowingStream<[Int16], Error> { packets.testPackets }
    #endif

    private var tail = [Int16]()
    private var received = 0
    private var origin: CMTime?
    private var previous: (time: CMTime, count: Int)?
    enum Fault: String, Error { case format, copy, clock, gap, limit, overflow, packet, noAudio }
    private var fault: Fault?

    func failureReason() async -> Fault? {
        await withCheckedContinuation { result in
            queue.async { result.resume(returning: self.fault) }
        }
    }

    // Capture queue only. Preserve the original cause before cancellation wakes recognition.
    private func fail(_ reason: Fault) {
        if fault == nil { fault = reason }
        cancel()
    }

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
        ingest(buffer)
    }

    private func ingest(_ buffer: CMSampleBuffer) {
        guard !closed else { return }
        let n = CMSampleBufferGetNumSamples(buffer)
        guard (1...8192).contains(n), let desc = CMSampleBufferGetFormatDescription(buffer),
              let fmt = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              fmt.mFormatID == kAudioFormatLinearPCM, fmt.mSampleRate == 16000,
              fmt.mChannelsPerFrame == 1, fmt.mBitsPerChannel == 16, fmt.mBytesPerFrame == 2,
              fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              fmt.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian) == 0
        else { fail(.format); return }
        // The backing block may have alignment padding beyond the reported frames.
        var samples = [Int16](repeating: 0, count: n)
        let status = samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            return CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(n), into: &list)
        }
        guard status == noErr else { fail(.copy); return }
        consume(samples, at: CMSampleBufferGetPresentationTimeStamp(buffer))
    }

    private func consume(_ samples: [Int16], at time: CMTime) {
        if origin == nil { origin = time }
        guard let origin, time.isNumeric, time.epoch == origin.epoch else { fail(.clock); return }
        guard received + samples.count <= 19 * 16000 else { fail(.limit); return }
        // Device presentation time is a clock estimate. Use actual PCM counts for
        // packet stamps, with a 1 ms jitter budget and 200 ppm total drift.
        if let previous {
            let delta = CMTimeSubtract(time, previous.time).seconds * 16000
            let elapsed = CMTimeSubtract(time, origin).seconds * 16000
            guard delta > 0, abs(delta - Double(previous.count)) <= 16,
                  abs(elapsed - Double(received)) <= 16 + Double(received) * 0.0002
            else { fail(.gap); return }
        }
        previous = (time, samples.count)
        received += samples.count
        tail += samples
        do {
            var ready = false
            while tail.count >= 320 {
                let start = UInt64(received - tail.count) * 62500
                let packet = Array(tail.prefix(320))
                try packets.append(startNs: start, samples: packet)
                ready = endpoint?.push(packet, startNs: start) == true
                tail.removeFirst(320)
            }
            // Consider the entire source buffer before notifying Pilot.
            if ready, let notification {
                endpoint = nil
                DispatchQueue.main.async { notification.deliver() }
            }
        } catch SpeechPackets.Failure.overflow { fail(.overflow) }
        catch { fail(.packet) }
    }

    // Replay a source packet through the same queue without opening a device.
    func replay(_ samples: [Int16], offset: Int) {
        queue.async {
            guard !self.closed else { return }
            // Exercise the same Core Media extraction used by the device.
            let bytes = samples.count * 2
            var block: CMBlockBuffer?
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                              channels: 1, interleaved: true),
                  CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                      blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                      flags: 0, blockBufferOut: &block) == noErr, let block,
                  samples.withUnsafeBytes({ ptr in
                      CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block,
                                                    offsetIntoDestination: 0, dataLength: bytes)
                  }) == noErr else { self.fail(.copy); return }
            var sample: CMSampleBuffer?
            let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil,
                dataBuffer: block, formatDescription: format.formatDescription, sampleCount: samples.count,
                presentationTimeStamp: CMTime(value: Int64(offset), timescale: 16000),
                packetDescriptions: nil, sampleBufferOut: &sample)
            guard status == noErr, let sample else { self.fail(.format); return }
            self.ingest(sample)
        }
    }

    func finish() {
        notification?.cancel()
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.session.stopRunning()
            guard self.received > 0 else { self.fail(.noAudio); return }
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
            } catch { self.fail(.packet) }
        }
    }

    func cancel() {
        notification?.cancel()
        packets.cancel()
        queue.async {
            self.closed = true
            self.tail.removeAll()
            if self.session.isRunning { self.session.stopRunning() }
        }
    }
}
