import CoreGraphics
import Foundation
import FreeDiveMacCore

// Simulate a window above and left of the primary display with a 32 pt title bar.
func checkNegativeOrigin() throws {
    let transform = MacCoordinateTransform(primaryDisplayHeight: 982)
    let content = transform.topLeftRect(fromAppKit: CGRect(x: -1200, y: 1066, width: 864, height: 566))
    let source = CGRect(x: -1201, y: -682, width: 866, height: 598)
    let policy = CapturePolicy(generation: 1, windowID: 1, content: content,
        vault: CGRect(x: -1100, y: -450, width: 80, height: 40),
        protectedTab: false, secureFocus: false, certain: true)
    let covered = CGRect(x: 100, y: 200, width: 80, height: 40)
    let visible = CGRect(x: 240, y: 200, width: 80, height: 40)
    guard content == CGRect(x: -1200, y: -650, width: 864, height: 566),
          policy.localMask == covered,
          let ctx = CGContext(data: nil, width: 1732, height: 1196, bitsPerComponent: 8, bytesPerRow: 1732,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
    else { throw ProbeFailure.geometry }
    // White content with black borders. Core Graphics draws from the bottom left.
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 2, y: 0, width: 1728, height: 1132))
    guard let raw = ctx.makeImage() else { throw ProbeFailure.bitmap }
    let image = try ProbeImage.contentImage(raw, source: source, content: content, scale: 2)
    var queue = ProbeQueue()
    try queue.offer(image, landmarks: [Landmark(name: "hidden", frame: covered),
                                      Landmark(name: "visible", frame: visible)], started: policy, current: policy)
    guard let frame = queue.take(current: policy), frame.landmarks.map(\.name) == ["visible"],
          frame.overview.isBlack(covered), frame.crop.isBlack(covered),
          !frame.overview.isBlack(visible), !frame.crop.isBlack(visible)
    else { throw ProbeFailure.redaction }
    // Downsampling can hide a shifted border at a corner. Check every edge pixel.
    let overview = frame.overview
    let pixels = overview.pixels
    let width = overview.width
    guard pixels.prefix(width).allSatisfy({ $0 == 255 }),
          pixels.suffix(width).allSatisfy({ $0 == 255 }),
          stride(from: 0, to: pixels.count, by: width).allSatisfy({
              pixels[$0] == 255 && pixels[$0 + width - 1] == 255
          }) else { throw ProbeFailure.geometry }
}
