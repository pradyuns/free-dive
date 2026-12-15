import CoreGraphics
import Foundation

// All rectangles are in top-left logical points, including on secondary displays.
struct CapturePolicy: Equatable {
    let generation: Int
    let windowID: Int
    let content: CGRect
    let vault: CGRect?
    let protectedTab: Bool
    let secureFocus: Bool
    let certain: Bool

    var allowsCapture: Bool {
        certain && !protectedTab && !secureFocus && !content.isEmpty
    }

    var localMask: CGRect? {
        guard let vault, vault.intersects(content) else { return nil }
        return vault.intersection(content).offsetBy(dx: -content.minX, dy: -content.minY)
    }
}

struct Landmark {
    let name: String
    let frame: CGRect
}

struct ProbeImage {
    let region: CGRect
    let width: Int
    let height: Int
    let pixels: [UInt8]

    func pixelBounds(_ rect: CGRect) -> CGRect {
        let sx = CGFloat(width) / region.width
        let sy = CGFloat(height) / region.height
        return CGRect(x: (rect.minX - region.minX) * sx, y: (rect.minY - region.minY) * sy,
                      width: rect.width * sx, height: rect.height * sy).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
    }

    func isBlack(_ rect: CGRect) -> Bool {
        let bounds = pixelBounds(rect)
        guard !bounds.isEmpty else { return false }
        for y in Int(bounds.minY)..<Int(bounds.maxY) {
            let row = y * width
            if pixels[(row + Int(bounds.minX))..<(row + Int(bounds.maxX))].contains(where: { $0 != 0 }) {
                return false
            }
        }
        return true
    }

    // No alpha channel. Mask before resampling to avoid bleeding source pixels
    // into adjacent samples, and round out again at the destination resolution.
    static func views(_ raw: CGImage, content: CGSize, mask: CGRect?, crop: CGRect) -> (ProbeImage, ProbeImage)? {
        func context(_ w: Int, _ h: Int) -> CGContext? {
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        }
        let full = CGRect(origin: .zero, size: content)
        let sx = CGFloat(raw.width) / content.width, sy = CGFloat(raw.height) / content.height
        let nativeCrop = crop.applying(CGAffineTransform(scaleX: sx, y: sy)).integral
        guard full.contains(crop), let native = context(raw.width, raw.height) else { return nil }
        native.draw(raw, in: CGRect(x: 0, y: 0, width: raw.width, height: raw.height))
        if let mask {
            let rect = mask.applying(CGAffineTransform(scaleX: sx, y: sy)).integral
            native.setFillColor(gray: 0, alpha: 1)
            native.fill(CGRect(x: rect.minX, y: CGFloat(raw.height) - rect.maxY, width: rect.width, height: rect.height))
        }
        guard let clean = native.makeImage(), let detail = clean.cropping(to: nativeCrop) else { return nil }
        func raster(_ image: CGImage, _ region: CGRect, _ w: Int, _ h: Int) -> ProbeImage? {
            guard let ctx = context(w, h), let data = ctx.data else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let mask {
                let rect = CGRect(x: (mask.minX - region.minX) * CGFloat(w) / region.width,
                                  y: (region.maxY - mask.maxY) * CGFloat(h) / region.height,
                                  width: mask.width * CGFloat(w) / region.width,
                                  height: mask.height * CGFloat(h) / region.height).integral
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(rect)
            }
            let bytes = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h)
            return ProbeImage(region: region, width: w, height: h, pixels: Array(bytes))
        }
        let scale = min(1, 1024 / CGFloat(raw.width))
        let actualCrop = nativeCrop.applying(CGAffineTransform(scaleX: 1 / sx, y: 1 / sy))
        guard let overview = raster(clean, full, Int(CGFloat(raw.width) * scale), Int(CGFloat(raw.height) * scale)),
              let zoom = raster(detail, actualCrop, detail.width, detail.height) else { return nil }
        return (overview, zoom)
    }
}

struct ProbeFrame {
    let policy: CapturePolicy
    let overview: ProbeImage
    let crop: ProbeImage
    let landmarks: [Landmark]

    static func prepare(_ image: CGImage, landmarks: [Landmark], started: CapturePolicy,
                        current: CapturePolicy) -> ProbeFrame? {
        guard started == current, current.allowsCapture else { return nil }
        let mask = current.localMask
        // Fixed region of interest, independent of the seed or the requested target.
        let area = TargetTrial.playArea
        guard let (overview, crop) = ProbeImage.views(image, content: current.content.size, mask: mask, crop: area)
        else { return nil }
        let safe = landmarks.filter { area.contains($0.frame) && mask?.intersects($0.frame) != true }
        return ProbeFrame(policy: current, overview: overview, crop: crop, landmarks: safe)
    }
}

// One slot per controlled session. Never deliver a stale frame or retry it.
struct ProbeQueue {
    var pending: ProbeFrame?

    mutating func take(current: CapturePolicy) -> ProbeFrame? {
        defer { pending = nil }
        guard current.allowsCapture, pending?.policy == current else { return nil }
        return pending
    }
}
