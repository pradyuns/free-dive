import AppKit
import Foundation
import FreeDiveMacCore

let args = CommandLine.arguments
if args.contains("--smoke-check") {
    let transform = MacCoordinateTransform(primaryDisplayHeight: 982.0)
    let flipped = transform.appKitPoint(fromTopLeft: CGPoint(x: 400, y: -200))
    precondition(flipped == CGPoint(x: 400, y: 1182), "Primary-height flip failed")
    print("FreeDiveMacHost smoke-check passed (PID \(ProcessInfo.processInfo.processIdentifier))")
    exit(0)
}

let overlayDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("ui/overlay", isDirectory: true)

if args.contains("--overlay-check") {
    _ = NSApplication.shared
    checkNativeControls()
    checkReviewPanel()
    checkRecipientFlow()
    checkInk(overlayDirectory)
    exit(0)
}

if args.contains("--overlay-demo") {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let demo = OverlayDemo(directory: overlayDirectory)
    demo.run()
    withExtendedLifetime(demo) { app.run() }
    exit(0)
}

print("FreeDiveMacHost scaffold. Live capture and input are not connected.")
