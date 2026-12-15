import AVFoundation
import Foundation
import FreeDiveMacCore

// Never retain samples beyond this command. A pre-existing grant and the
// explicit --mic flag are both necessary. No system audio or file recording.
private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var start: UInt64?
    private var endpointer = SpeechEndpointer(startNs: DispatchTime.now().uptimeNanoseconds)

    func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard time.isHostTimeValid, let channel = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let first = UInt64(AVAudioTime.seconds(forHostTime: time.hostTime) * 1e9)
        let last = first + UInt64(Double(frames) / buffer.format.sampleRate * 1e9)
        var energy: Float = 0
        for i in 0..<frames { energy += channel[0][i] * channel[0][i] }
        let rms = frames > 0 ? (energy / Float(frames)).squareRoot() : 0
        lock.withLock {
            if start == nil { start = first }
            endpointer.push(rms: rms, startNs: first, endNs: last)
            let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
            // Room for the endpointer's 20 s cap at the device's own rate.
            let cap = Int(buffer.format.sampleRate * 21) * MemoryLayout<Float>.size
            if data.count + bytes <= cap { data.append(Data(bytes: channel[0], count: bytes)) }
        }
    }

    func shouldStop() -> Bool {
        lock.withLock { endpointer.shouldStop(nowNs: DispatchTime.now().uptimeNanoseconds) }
    }

    /// End of the last voiced audio, or now if no speech was heard.
    func speechEndNs() -> UInt64 {
        lock.withLock { endpointer.speechEndNs ?? DispatchTime.now().uptimeNanoseconds }
    }

    func packet(rate: Double) throws -> [String: Any] {
        try lock.withLock {
            guard let start, !data.isEmpty else { throw SessionError.unavailable }
            return ["t_ns": start, "rate": rate, "mono_f32le": data.base64EncodedString()]
        }
    }
}

@MainActor
func commandAudio(enabled: Bool, instruction: String) async throws -> (packet: [String: Any], speechEndNs: UInt64)? {
    guard enabled else { return nil }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
          let terminal = FileHandle(forWritingAtPath: "/dev/tty") else { throw SessionError.unavailable }
    defer { try? terminal.close() }
    let engine = AVAudioEngine()
    let node = engine.inputNode
    let format = node.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0, !format.isInterleaved,
          format.commonFormat == .pcmFormatFloat32 else { throw SessionError.unavailable }
    let samples = Samples()
    node.installTap(onBus: 0, bufferSize: 1024, format: format, block: samples.append)
    defer { engine.stop(); node.removeTap(onBus: 0) }
    try terminal.write(contentsOf: Data("Read aloud now. Recording stops when you pause for a second: \(instruction)\n".utf8))
    try engine.start()
    while !samples.shouldStop() { try await Task.sleep(for: .milliseconds(50)) }
    engine.stop()
    return (try samples.packet(rate: format.sampleRate), samples.speechEndNs())
}
