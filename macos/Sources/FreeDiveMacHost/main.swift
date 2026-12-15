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

print("FreeDiveMacHost scaffold. Live capture and input are not connected.")
