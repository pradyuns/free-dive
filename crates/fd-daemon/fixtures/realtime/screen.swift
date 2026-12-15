import AppKit
// Synthetic benchmark screen, 960x540 points at 1x. Rects must match realtime.rs TARGETS.
let w = 960, h = 540
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
// Flip so y grows downward like screen coordinates.
let t = NSAffineTransform(); t.translateX(by: 0, yBy: CGFloat(h)); t.scaleX(by: 1, yBy: -1); t.concat()
NSColor(white: 0.95, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
NSColor(white: 0.85, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: w, height: 40).fill()
func label(_ s: String, _ r: NSRect, _ color: NSColor = .black, size: CGFloat = 24) {
  let p = NSMutableParagraphStyle(); p.alignment = .center
  let a: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: p]
  let str = NSAttributedString(string: s, attributes: a)
  let sh = str.size().height
  // Undo the flip locally so text is upright.
  NSGraphicsContext.saveGraphicsState()
  let f = NSAffineTransform(); f.translateX(by: 0, yBy: r.midY); f.scaleX(by: 1, yBy: -1); f.translateX(by: 0, yBy: -r.midY); f.concat()
  str.draw(in: NSRect(x: r.minX, y: r.midY - sh / 2, width: r.width, height: sh))
  NSGraphicsContext.restoreGraphicsState()
}
label("Synthetic Editor", NSRect(x: 0, y: 6, width: w, height: 28), size: 18)
let buttons: [(String, NSRect, NSColor)] = [
  ("Save", NSRect(x: 60, y: 80, width: 140, height: 56), .systemBlue),
  ("Cancel", NSRect(x: 240, y: 80, width: 140, height: 56), .gray),
  ("Delete", NSRect(x: 420, y: 80, width: 140, height: 56), .systemRed),
  ("Export", NSRect(x: 600, y: 80, width: 140, height: 56), .systemGreen),
  ("Settings", NSRect(x: 780, y: 80, width: 140, height: 56), .darkGray),
  ("Archive", NSRect(x: 60, y: 420, width: 140, height: 56), .brown),
  ("Share", NSRect(x: 780, y: 420, width: 140, height: 56), .systemPurple),
]
for (s, r, c) in buttons { c.setFill(); NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).fill(); label(s, r, .white) }
let search = NSRect(x: 60, y: 200, width: 480, height: 56)
NSColor.white.setFill(); NSBezierPath(roundedRect: search, xRadius: 8, yRadius: 8).fill()
NSColor.gray.setStroke(); let sp = NSBezierPath(roundedRect: search, xRadius: 8, yRadius: 8); sp.lineWidth = 2; sp.stroke()
label("Search", search, .gray)
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
