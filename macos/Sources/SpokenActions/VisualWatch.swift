import CoreGraphics

/// One worker per watch. Replacing the pending image also invalidates an
/// in-flight answer, even if the pixels later return to their old value.
@MainActor
final class VisualWatch {
    private let phrase: String
    private let freshness: Duration
    private let validate: @MainActor () async -> Bool
    private let publish: @MainActor (VisualGuidance) -> Void
    private let lost: @MainActor () -> Void
    private var pending: (image: CGImage, began: ContinuousClock.Instant)?
    private(set) var worker: Task<Void, Never>?
    private var stopped = false

    init(phrase: String, freshness: Duration, validate: @escaping @MainActor () async -> Bool,
         publish: @escaping @MainActor (VisualGuidance) -> Void, lost: @escaping @MainActor () -> Void) {
        self.phrase = phrase
        self.freshness = freshness
        self.validate = validate
        self.publish = publish
        self.lost = lost
    }

    func stop() {
        stopped = true
        pending = nil
        worker?.cancel()
        worker = nil
    }

    func submit(_ image: CGImage, began: ContinuousClock.Instant) {
        guard !stopped else { return }
        pending = (image, began)
        guard worker == nil else { return }
        worker = Task { await drain() }
        publish(.checking)
    }

    private func drain() async {
        defer { worker = nil }
        while let frame = pending, !Task.isCancelled {
            pending = nil
            do {
                guard frame.began.duration(to: .now) <= freshness else { break }
                let result = try await VisualRecognition.read(frame.image, phrase: phrase)
                try Task.checkCancellation()
                if pending != nil { continue }
                guard await validate() else { break }
                try Task.checkCancellation()
                if pending != nil { continue }
                guard frame.began.duration(to: .now) <= freshness else { break }
                publish(result)
                if pending == nil { return }
            } catch {
                if pending == nil { break }
            }
        }
        guard !stopped else { return }
        stop()
        lost()
    }
}
