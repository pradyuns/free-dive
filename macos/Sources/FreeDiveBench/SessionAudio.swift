import AVFoundation
import Foundation

// Never retain samples beyond this command. A pre-existing grant and the
// explicit --mic flag are both necessary. No system audio or file recording.
private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var start: UInt64?

    func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard time.isHostTimeValid, let channel = buffer.floatChannelData else { return }
        lock.withLock {
            if start == nil {
                start = UInt64(AVAudioTime.seconds(forHostTime: time.hostTime) * 1e9)
            }
            let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
            if data.count + bytes <= 4_000_000 { data.append(Data(bytes: channel[0], count: bytes)) }
        }
    }

    func packet(rate: Double) throws -> [String: Any] {
        try lock.withLock {
            guard let start, !data.isEmpty else { throw SessionError.unavailable }
            return ["t_ns": start, "rate": rate, "mono_f32le": data.base64EncodedString()]
        }
    }
}

@MainActor
func commandAudio(enabled: Bool, instruction: String) async throws -> [String: Any]? {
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
    try terminal.write(contentsOf: Data("Read aloud during the next six seconds: \(instruction)\n".utf8))
    try engine.start()
    try await Task.sleep(for: .seconds(6))
    engine.stop()
    return try samples.packet(rate: format.sampleRate)
}
