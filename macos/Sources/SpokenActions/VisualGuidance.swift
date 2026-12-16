import Vision

enum VisualGuidance: Equatable, Sendable {
    case checking, missing, found(location: String), ambiguous(count: Int)

    var summary: String {
        switch self {
        case .checking: "Checking visible text…"
        case .missing: "No visible match"
        case .found(let location): "1 visible match · \(location)"
        case .ambiguous(let count): "\(count) visible matches · ambiguous"
        }
    }
}

enum VisualRecognition {
    // Only the count and coarse position leave the recognition worker.
    static func read(_ image: CGImage, phrase: String) async throws -> VisualGuidance {
        try Task.checkCancellation()
        guard !phrase.isEmpty else { return .missing }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.008
        try VNImageRequestHandler(cgImage: image).perform([request])
        try Task.checkCancellation()
        var count = 0
        var location: String?
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let line = candidate.string
            var start = line.startIndex
            while start < line.endIndex,
                  let range = line.range(of: phrase, options: .caseInsensitive, range: start..<line.endIndex) {
                guard !range.isEmpty else { break }
                count += 1
                if count == 1 {
                    location = try candidate.boundingBox(for: range).map { position($0.boundingBox) }
                }
                start = range.upperBound
            }
        }
        if count > 1 { return .ambiguous(count: count) }
        guard let location else { return .missing }
        return .found(location: location)
    }

    private static func position(_ box: CGRect) -> String {
        let third: CGFloat = 1 / 3
        let x = box.midX < third ? "left" : box.midX > 2 * third ? "right" : "center"
        // Vision's normalized origin is the bottom left.
        let y = box.midY < third ? "bottom" : box.midY > 2 * third ? "top" : "middle"
        return "\(y) \(x)"
    }
}
