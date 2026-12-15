import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private func rect(_ box: CGRect) -> [String: CGFloat] {
    ["x": box.minX, "y": box.minY, "width": box.width, "height": box.height]
}

private func bitmap(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
}

@main
struct Producer {
    @MainActor
    static func main() async throws {
        let window = CaptureWindow(id: 7, pid: 1)
        let scope = CaptureScope(
            window: window, generation: 3, tab: 1,
            frame: CGRect(x: -160, y: -96, width: 128, height: 80), scale: 2,
            masks: [CGRect(x: -144, y: -88, width: 32, height: 16)],
            elements: [], sensitivity: .safe)
        let gate = WindowCaptureGate(selected: window, overviewSizing: .logicalPoints)
        gate.observe(scope, sequence: 1)
        let ticket = gate.begin()!
        let raw = bitmap(256, 160)
        raw.setFillColor(gray: 1, alpha: 1)
        raw.fill(CGRect(x: 0, y: 0, width: 256, height: 160))
        gate.observe(scope, sequence: 2)
        try await gate.stage(raw.makeImage()!, ticket: ticket, crop: nil, speechOnset: false)
        gate.observe(scope, sequence: 3)
        let frame = gate.take(.prefill)!

        let source = CGImageSourceCreateWithData(frame.overview as CFData, nil)!
        precondition(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        let width = metadata[kCGImagePropertyPixelWidth] as! Int
        let height = metadata[kCGImagePropertyPixelHeight] as! Int
        precondition(width == 128 && height == 80)
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(image.width == width && image.height == height)
        let decoded = bitmap(width, height)
        decoded.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Allow resampling to dim white pixels just outside the mask. Require black throughout it.
        withExtendedLifetime(decoded) {
            let pixels = decoded.data!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    let masked = (16..<48).contains(x) && (8..<24).contains(y)
                    let gray = pixels[y * decoded.bytesPerRow + x]
                    precondition(masked ? gray < 24 : gray > 180, "unexpected pixel at \(x),\(y)")
                }
            }
        }

        let display: [String: Any] = [
            "display_id": 2, "bounds": rect(CGRect(x: -1920, y: -1080, width: 1920, height: 1080)),
            "backing_scale_x": scope.scale, "backing_scale_y": scope.scale, "primary_display_height": 982
        ]
        let wire: [String: Any] = [
            "frame_id": 1, "monotonic_ns": 2, "policy_generation": frame.generation,
            "region": ["display": display, "bounds": rect(frame.windowBounds),
                       "width_px": width, "height_px": height] as [String: Any],
            "overview_jpeg": Array(frame.overview),
            "applied_opaque_masks": frame.masks.map { ["bounds": rect($0), "reason": "fixture"] as [String: Any] }
        ]
        try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: wire))
    }
}
