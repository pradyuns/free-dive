// Draws the two synthetic CHA-7 frames. Run: swift make_frames.swift (writes frame_a.png, frame_b.png here).
// Target rects must match TARGETS_A / TARGETS_B in crates/fd-daemon/src/prefill.rs.
import AppKit

func draw(_ name: String, title: String, boxes: [(String, CGRect, NSColor)]) {
    let size = NSSize(width: 800, height: 500)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 500, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    // Flip so rects use top-left origin like the logical capture space.
    ctx.cgContext.translateBy(x: 0, y: size.height)
    ctx.cgContext.scaleBy(x: 1, y: -1)
    NSColor(white: 0.96, alpha: 1).setFill(); NSRect(origin: .zero, size: size).fill()
    NSColor(white: 0.85, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: 800, height: 60).fill()
    let font = NSFont.systemFont(ofSize: 18, weight: .medium)
    func text(_ s: String, _ r: CGRect, _ color: NSColor = .black) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let str = NSAttributedString(string: s, attributes: attrs)
        let sz = str.size()
        ctx.cgContext.saveGState()
        ctx.cgContext.translateBy(x: r.midX - sz.width / 2, y: r.midY + sz.height / 2 - 4)
        ctx.cgContext.scaleBy(x: 1, y: -1)
        str.draw(at: .zero)
        ctx.cgContext.restoreGState()
    }
    text(title, CGRect(x: 0, y: 0, width: 800, height: 60))
    for (label, r, color) in boxes {
        color.setFill(); NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        text(label, r, color == NSColor.white ? .black : .white)
    }
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: name))
}

let blue = NSColor(red: 0.15, green: 0.4, blue: 0.85, alpha: 1)
let gray = NSColor(white: 0.45, alpha: 1)
draw("frame_a.png", title: "Draft: Quarterly notes (unsaved)", boxes: [
    ("Priya Raman", CGRect(x: 40, y: 120, width: 220, height: 40), .white),
    ("Marcus Lee", CGRect(x: 40, y: 180, width: 220, height: 40), .white),
    ("Ana Souza", CGRect(x: 40, y: 240, width: 220, height: 40), .white),
    ("Export", CGRect(x: 320, y: 400, width: 120, height: 44), gray),
    ("Cancel", CGRect(x: 470, y: 400, width: 120, height: 44), gray),
    ("Save", CGRect(x: 620, y: 400, width: 120, height: 44), blue),
])
draw("frame_b.png", title: "Quarterly notes (saved)", boxes: [
    ("Close", CGRect(x: 620, y: 80, width: 120, height: 44), gray),
    ("Ana Souza", CGRect(x: 40, y: 120, width: 220, height: 40), .white),
    ("Priya Raman", CGRect(x: 40, y: 180, width: 220, height: 40), .white),
    ("Marcus Lee", CGRect(x: 40, y: 240, width: 220, height: 40), .white),
])
