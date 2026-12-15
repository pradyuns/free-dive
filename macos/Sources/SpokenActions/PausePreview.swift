import Foundation
import FreeDiveMacCore

struct PreviewEvent: Encodable {
    let text: String
    let readyMs: Double
    var retractedMs: Double?
}

// A read-only display model. No access to the conversation, bridge or Final.
@MainActor
final class PausePreview {
    private var audio: [[Int16]] = []
    private var pending: Task<Void, Never>?
    private var candidate: String?
    private(set) var visible: String?
    private(set) var events: [PreviewEvent] = []
    private(set) var errors = 0
    private(set) var superseded = 0

    #if compiler(>=6.2)
    @available(macOS 26, *)
    func push(_ samples: [Int16], start: UInt64, end: UInt64, voiced: UInt64?) {
        audio.append(samples)
        guard let voiced else { return }
        if end == voiced {
            if visible != nil {
                events[events.count - 1].retractedMs = ms(now() - start)
            } else if pending != nil || candidate != nil {
                superseded += 1
            }
            clear()
            return
        }
        // Start decoding ahead of the display threshold. Publish only on a
        // quiet packet, after checking for resumed speech on that packet.
        if end - voiced == 160_000_000 {
            pending = Task { [audio] in
                defer { if !Task.isCancelled { pending = nil } }
                do {
                    let copy = try SpeechPackets(snapshot: audio)
                    let text = try await copy.transcript(locale: Locale(identifier: "en-US"), hints: [])
                    // Cancellation and publication are serialized on the main actor.
                    try Task.checkCancellation()
                    candidate = text
                } catch {
                    if !Task.isCancelled { errors += 1 }
                }
            }
        }
        if end - voiced >= 260_000_000, let text = candidate {
            candidate = nil
            visible = text
            events.append(PreviewEvent(text: text, readyMs: ms(now() - start)))
        }
    }
    #endif

    func clear() {
        pending?.cancel()
        pending = nil
        candidate = nil
        visible = nil
    }
}
