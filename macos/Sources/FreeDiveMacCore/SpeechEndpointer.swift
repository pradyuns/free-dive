/// Decides when a spoken command is over, so recording follows the speaker instead of a fixed
/// interval. A buffer is voiced when its RMS exceeds 5× the noise estimate and an absolute
/// 0.004 (about -48 dBFS). Speech begins once about 200 ms of voiced audio builds up in a leaky
/// accumulator, so a click or key tap fades out instead of counting. The command ends after 1 s
/// of silence once speech has begun, after 8 s if no speech begins, and after 20 s in any case.
///
/// The noise estimate starts at a typical room level (0.002), so speech from the first buffer is
/// heard. It updates only on unvoiced buffers outside speech (never while speech is building or
/// has begun), falls at most 10% per buffer (one stray quiet buffer cannot latch it low) and
/// rises toward louder room noise.
///
/// shortcut: energy and a silence timer only, with no check that the sentence is finished, so a
/// pause longer than 1 s mid-dictation ends the command (CHA-33). A room louder than about
/// -40 dBFS at the start reads as speech until the 20 s cap.
public struct SpeechEndpointer {
    public static let silenceNs: UInt64 = 1_000_000_000
    public static let noSpeechNs: UInt64 = 8_000_000_000
    public static let maxNs: UInt64 = 20_000_000_000
    static let onsetNs: UInt64 = 200_000_000
    static let initialFloor: Float = 0.002
    static let marginOverFloor: Float = 5
    static let minThreshold: Float = 0.004

    private let startNs: UInt64
    private var floor = initialFloor
    private var voicedNs: UInt64 = 0
    /// End of the last voiced buffer, once speech has begun.
    public private(set) var speechEndNs: UInt64?

    public init(startNs: UInt64) {
        self.startNs = startNs
    }

    /// `rms` of one mono buffer spanning `startNs..<endNs` on the host uptime clock.
    public mutating func push(rms: Float, startNs: UInt64, endNs: UInt64) {
        let duration = endNs > startNs ? endNs - startNs : 0
        guard rms > max(floor * Self.marginOverFloor, Self.minThreshold) else {
            // Dips between syllables are not room noise: freeze the floor while speech is building
            // or has begun. Digital zeros carry no estimate of the room's noise.
            if speechEndNs == nil && voicedNs == 0 && rms > 1e-6 {
                floor = rms < floor ? max(rms, floor * 0.9) : floor + (rms - floor) * 0.05
            }
            voicedNs -= min(voicedNs, duration / 2)
            return
        }
        voicedNs += duration
        if speechEndNs != nil || voicedNs >= Self.onsetNs { speechEndNs = endNs }
    }

    public func shouldStop(nowNs: UInt64) -> Bool {
        let elapsed = nowNs > startNs ? nowNs - startNs : 0
        if elapsed >= Self.maxNs { return true }
        guard let end = speechEndNs else { return elapsed >= Self.noSpeechNs }
        return nowNs >= end + Self.silenceNs
    }
}
