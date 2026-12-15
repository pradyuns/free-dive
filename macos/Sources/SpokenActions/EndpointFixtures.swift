import Foundation

// Construction and scoring know the reference. The listener gets only a packet source.
struct EndpointFixture {
    let name: String
    let words: String
    let scope: String?
    let proposal: Message?
    let pcm: [Int16]
    let noisy: Bool
    let edit: Bool

    var referenceNs: UInt64? { pcm.isEmpty ? nil : UInt64(pcm.count) * 62_500 }

    // Endless room tone, including during pauses and after the last word.
    func source() -> () -> [Int16] {
        var offset = 0
        var seed: UInt32 = 42
        return {
            (0..<320).map { _ in
                let voice = offset < pcm.count ? pcm[offset] : 0
                offset += 1
                seed = seed &* 1664525 &+ 1013904223
                let noise = noisy ? Int(seed >> 24) - 128 : 0
                return Int16(clamping: Int(voice) + noise)
            }
        }
    }

    @MainActor
    static func suite(directory: URL, controls: Bool) throws -> [Self] {
        var cache: [String: [Int16]] = [:]
        func voiced(_ words: String) throws -> [Int16] {
            if let samples = cache[words] { return samples }
            let clip = try DictationClip(words, directory: directory, index: cache.count)
            let samples = clip.samples.prefix(Int(clip.endNs / 62_500))
            guard let first = samples.firstIndex(where: { $0.magnitude > 330 })
            else { throw Failure("empty speech") }
            let trimmed = Array(samples[first...])
            cache[words] = trimmed
            return trimmed
        }
        var cases = [Self]()
        func add(_ name: String, _ left: String, _ scope: String, _ proposal: Message? = nil,
                 gap: Int = 0, then right: String = "", noisy: Bool = false,
                 edit: Bool = false, last: String = "") throws {
            var pcm = [Int16](repeating: 0, count: 3200)
            pcm += try voiced(left)
            let suffixes = [right, last].filter { !$0.isEmpty }
            for suffix in suffixes {
                pcm += [Int16](repeating: 0, count: gap * 16)
                pcm += try voiced(suffix)
            }
            let words = ([left] + suffixes).joined(separator: " ")
            cases.append(Self(name: name, words: words, scope: scope, proposal: proposal,
                              pcm: pcm, noisy: noisy, edit: edit))
        }
        let draft = Message(thread: "alice", body: "see you soon")
        let send = "Send a message to Ben saying lunch tomorrow"
        let lunch = Message(thread: "ben", body: "lunch tomorrow")
        try add("draft", "Draft a message to Alice saying see you soon", "prepare", draft)
        try add("clean", send, "review", lunch)
        try add("background", send, "review", lunch, noisy: true)
        try add("duplicate", "Send a message to Sam saying hello", "review")
        try add("bodyEdited", send, "review", edit: true)
        try add("interruption", "Send a message to Alice", "cancel", gap: 300, then: "Cancel")
        for gap in stride(from: 200, through: 900, by: 100) {
            try add("mid-\(gap)", "Draft a message to Alice", "prepare", draft,
                    gap: gap, then: "saying see you soon")
            if gap.isMultiple(of: 200) {
                try add("correction-\(gap)", send, "hold", gap: gap, then: "Actually lunch today")
            } else {
                try add("negation-\(gap)", send, "prepare", gap: gap, then: "Do not send it")
            }
        }
        cases.append(Self(name: "noiseOnly", words: "", scope: nil, proposal: nil,
                          pcm: [], noisy: true, edit: false))
        if controls {
            try add("shortPause", send, "prepare", gap: 260, then: "Do not send it")
            try add("nearPreview", send, "prepare", gap: 340, then: "Do not send it")
            try add("noisyNegation", send, "prepare", gap: 760, then: "Do not send it", noisy: true)
            try add("lateNegation", send, "prepare", gap: 940, then: "Do not send it")
            try add("lateDraft", "Draft a message to Alice", "prepare", draft,
                    gap: 940, then: "saying see you soon")
            try add("revisedAgain", send, "prepare", gap: 700, then: "Actually lunch today",
                    last: "Do not send it")
        }
        return cases
    }
}
