import AppKit
import ImageIO
import UniformTypeIdentifiers

enum FixturePNG {
    case appKit, unfiltered

    func encode(_ image: CGImage) throws -> Data {
        switch self {
        case .appKit:
            let rep = NSBitmapImageRep(cgImage: image)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw SessionError.invalid }
            return png
        case .unfiltered:
            let data = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { throw SessionError.invalid }
            // PNG_FILTER_NONE (0x08) disables row prediction, not DEFLATE.
            let options = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGCompressionFilter: 8]]
            CGImageDestinationAddImage(output, image, options as CFDictionary)
            guard CGImageDestinationFinalize(output), data.length > 0 else { throw SessionError.invalid }
            return data as Data
        }
    }
}

private func decoded(_ data: Data) throws -> CGImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetType(source) == UTType.png.identifier as CFString,
          CGImageSourceGetCount(source) == 1,
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
          image.width == 1728, image.height == 1132, image.bitsPerComponent == 8,
          image.colorSpace?.model == .rgb, [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
    else { throw SessionError.invalid }
    return image
}

// Normalize channel order and compare every pixel, including alpha, outside the timer.
private func rgba(_ image: CGImage) throws -> Data {
    let stride = image.width * 4
    var pixels = Data(count: stride * image.height)
    try pixels.withUnsafeMutableBytes { buffer in
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: stride, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw SessionError.invalid }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return pixels
}

func checkPNG(_ image: CGImage, seed: UInt64, task: String, index: Int) throws {
    func measure(_ encoder: FixturePNG) throws -> (Data, UInt64) {
        let start = DispatchTime.now().uptimeNanoseconds
        let png = try encoder.encode(image)
        return (png, DispatchTime.now().uptimeNanoseconds - start)
    }
    for iteration in 0..<5 {
        try autoreleasepool {
            let reversed = (Int(seed) + index + iteration) % 2 == 1
            let first = try measure(reversed ? .unfiltered : .appKit)
            let second = try measure(reversed ? .appKit : .unfiltered)
            let (base, candidate) = reversed ? (second, first) : (first, second)
            let a = try decoded(base.0), b = try decoded(candidate.0)
            guard a.colorSpace == b.colorSpace, try rgba(a) == rgba(b) else { throw SessionError.invalid }
            let row: [String: Any] = ["seed": seed, "task": task, "iteration": iteration,
                                      "candidate_first": reversed, "base_ns": base.1, "candidate_ns": candidate.1,
                                      "base_bytes": base.0.count, "candidate_bytes": candidate.0.count]
            print(String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self))
        }
    }
}
