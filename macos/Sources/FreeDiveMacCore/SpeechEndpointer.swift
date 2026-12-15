/// Decides when a spoken command is over, so recording follows the speaker instead of a fixed
/// interval. Speech is audio at least 6× (about 15.6 dB) louder than the quietest buffer heard
/// so far, held for 60 ms. The command ends after 1 s of silence once speech has begun, after
/// 8 s if no speech begins, and after 20 s in any case.
///
/// shortcut: energy and a silence timer only, with no check that the sentence is finished, so a
/// pause longer than 1 s mid-dictation ends the command. Upgrade to a turn model (for example
/// Smart Turn) on top of this when commands get cut off.
public struct SpeechEndpointer {
    public static let silenceNs: UInt64 = 1_000_000_000
    public static let noSpeechNs: UInt64 = 8_000_000_000
    public static let maxNs: UInt64 = 20_000_000_000
    static let onsetNs: UInt64 = 60_000_000
    static let marginOverFloor: Float = 6
    static let minThreshold: Float = 0.001

    private let startNs: UInt64
    private var floor = Float.infinity
    private var voicedSinceNs: UInt64?
    /// End of the last voiced buffer, once speech has begun.
    public private(set) var speechEndNs: UInt64?

    public init(startNs: UInt64) {
        self.startNs = startNs
    }

    /// `rms` of one mono buffer spanning `startNs..<endNs` on the host uptime clock.
    public mutating func push(rms: Float, startNs: UInt64, endNs: UInt64) {
        // Digital zeros carry no estimate of the room's noise.
        if rms > 1e-6 { floor = min(floor, rms) }
        guard rms > max(floor * Self.marginOverFloor, Self.minThreshold) else {
            voicedSinceNs = nil
            return
        }
        let since = voicedSinceNs ?? startNs
        voicedSinceNs = since
        if speechEndNs != nil || endNs >= since + Self.onsetNs { speechEndNs = endNs }
    }

    public func shouldStop(nowNs: UInt64) -> Bool {
        let elapsed = nowNs > startNs ? nowNs - startNs : 0
        if elapsed >= Self.maxNs { return true }
        guard let end = speechEndNs else { return elapsed >= Self.noSpeechNs }
        return nowNs >= end + Self.silenceNs
    }
}
