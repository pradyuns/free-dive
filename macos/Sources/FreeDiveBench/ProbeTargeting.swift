import Foundation

// A fixture-only baseline, not a model benchmark. Segment dark label/icon
// strokes using the four known row bands. Never read the evaluation layout.
struct Glyph {
    let center: CGPoint
    let samples: [Int]

    func distance(_ other: Glyph) -> Int {
        var sum = 0
        for i in samples.indices { sum += abs(samples[i] - other.samples[i]) }
        return sum
    }
}

extension ProbeImage {
    func glyphs() -> [Glyph] {
        var result = [Glyph]()
        for (top, bandHeight) in [(190, 66), (269, 66), (348, 66), (450, 34)] {
            let left = top == 450 ? 125 : 66
            let bounds = pixelBounds(CGRect(x: left, y: top, width: 560 - left, height: bandHeight))
            guard !bounds.isEmpty else { continue }
            let scale = CGFloat(width) / region.width
            let gap = Int(7 * scale)
            var groups = [CGRect]()
            for x in Int(bounds.minX)..<Int(bounds.maxX) {
                for y in Int(bounds.minY)..<Int(bounds.maxY) where pixels[y * width + x] < 165 {
                    let dot = CGRect(x: x, y: y, width: 1, height: 1)
                    if let last = groups.last, x - Int(last.maxX) <= gap {
                        groups[groups.count - 1] = last.union(dot)
                    } else {
                        groups.append(dot)
                    }
                }
            }
            for box in groups where box.height > 3 {
                var samples = [Int]()
                for y in 0..<12 {
                    let row = Int(box.minY + (CGFloat(y) + 0.5) * box.height / 12)
                    for x in 0..<24 {
                        let col = Int(box.minX + (CGFloat(x) + 0.5) * box.width / 24)
                        samples.append(Int(pixels[row * width + col]))
                    }
                }
                let point = CGPoint(x: region.minX + box.midX / scale,
                                    y: region.minY + box.midY * region.height / CGFloat(height))
                result.append(Glyph(center: point, samples: samples))
            }
        }
        return result
    }
}

struct ProbeScore: Encodable {
    var buttons = 0
    var icons = 0
    var misses = 0
    var elapsedNS: UInt64 = 0

    // Only the scorer has access to evaluation bounds.
    init(_ targets: [Target], predictions: [String: CGPoint], since start: UInt64) {
        elapsedNS = DispatchTime.now().uptimeNanoseconds - start
        for target in targets {
            if target.symbol == nil { buttons += 1 } else { icons += 1 }
            if predictions[target.id].map(target.frame.contains) != true { misses += 1 }
        }
    }

    static func visual(_ targets: [Target], image: ProbeImage, reference: ProbeImage,
                       training: [Target]) -> ProbeScore {
        let examples = reference.glyphs().compactMap { glyph -> (String, Glyph)? in
            guard let name = training.first(where: { $0.frame.contains(glyph.center) })?.id else { return nil }
            return (name, glyph)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let candidates = image.glyphs()
        var predictions = [String: CGPoint]()
        for (name, example) in examples {
            predictions[name] = candidates.min { example.distance($0) < example.distance($1) }?.center
        }
        return ProbeScore(targets, predictions: predictions, since: start)
    }
}
