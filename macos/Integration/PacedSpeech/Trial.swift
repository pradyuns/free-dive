import AppKit
import Foundation
import FreeDiveMacCore

// Target identities are observed only in the callback. The scorer runs separately.
@MainActor final class Receiver: NSObject {
    var hits: [String] = []
    @objc func record(_ sender: NSButton) { hits.append(sender.title) }
}

@main struct Trial {
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    @MainActor static func main() async throws {
        guard #available(macOS 26.0, *) else { throw SpeechPackets.Failure.unavailable }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let receiver = Receiver()
        let labels = "Atlas Beacon Cove Drift Echo Foam Gale Harbor Isle Star Heart Moon Flag Bell Bolt Cloud Leaf Bookmark"
            .split(separator: " ").map(String.init)
        let buttons = labels.map { label in
            let button = NSButton(title: label, target: receiver, action: #selector(Receiver.record(_:)))
            button.setAccessibilityLabel(label)
            return button
        }
        let hints = labels.map { "Click " + $0 }
        for argument in CommandLine.arguments.dropFirst() {
            let fields = argument.split(separator: ":")
            guard fields.count == 2, let id = Int(fields[0]), id >= 0,
                  ["release", "flush", "silence", "cancel", "truncate", "task-cancel"].contains(fields[1]) else { throw SpeechPackets.Failure.invalid }
            let mode = fields[1]
            var bytes = try Data(contentsOf: URL(fileURLWithPath: "\(id).pcm"))
            guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { throw SpeechPackets.Failure.invalid }
            let speechNs = UInt64(bytes.count) * 31_250
            bytes.append(Data(count: (640 - bytes.count % 640) % 640))
            let captureEnd = UInt64(bytes.count) * 31_250
            bytes.append(Data(count: mode == "silence" ? 32_000 : 4_480))
            let expectedSamples = bytes.count / 2
            if mode == "truncate" {
                // Simulate a dropped suffix, retaining only complete packets.
                bytes = bytes.prefix((bytes.count / 1280) * 640)
            }
            let turn = SpeechPackets()
            let recognition = Task {
                try await turn.transcript(locale: Locale(identifier: "en-US"), hints: hints)
            }
            let origin = now()
            for offset in stride(from: 0, to: bytes.count, by: 640) {
                let stamp = UInt64(offset) * 31_250
                let deadline = origin + min(stamp + 20_000_000, mode == "flush" ? captureEnd : UInt64.max)
                let time = now()
                if time < deadline { try await Task.sleep(nanoseconds: deadline - time) }
                let samples = bytes[offset..<(offset + 640)].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                try turn.append(startNs: stamp, samples: samples)
            }
            if mode == "truncate" {
                do {
                    try turn.release(expectedSamples: expectedSamples)
                    fatalError("accepted a truncated turn")
                } catch SpeechPackets.Failure.invalid {}
                if case .success = await recognition.result { fatalError("truncation returned text") }
                continue
            }
            if mode == "task-cancel" {
                recognition.cancel()
                if case .success = await recognition.result { fatalError("cancelled task returned text") }
                continue
            }
            if mode == "cancel" {
                turn.cancel()
                if case .success = await recognition.result { fatalError("cancel returned a transcript") }
                print("cancelled", id)
                continue
            }
            try turn.release(expectedSamples: expectedSamples)
            let release = now()
            let text = try await recognition.value
            let ready = now()
            // Never use these synthetic controls to drive a desktop or a real app.
            receiver.hits = []
            let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(
                CharacterSet(charactersIn: "."))).split(separator: " ")
            if words.count == 2 && words[0] == "click" {
                let matches = buttons.filter {
                    $0.isEnabled && !$0.isHidden && $0.accessibilityLabel()?.lowercased() == String(words[1])
                }
                if matches.count == 1 { matches[0].performClick(nil) }
            }
            let done = now()
            precondition(receiver.hits.count <= 1)
            let end = origin + speechNs
            print(id, mode, (release - end) / 1_000_000, (ready - release) / 1_000_000,
                  (done - end) / 1_000_000, receiver.hits.first ?? "-", separator: "\t")
            fflush(nil)
        }
    }
}
