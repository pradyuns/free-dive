import CoreGraphics
import Foundation
import FreeDiveMacCore
import ImageIO

// Only synthetic images and typed, value-free AX evidence enter this test.
@MainActor
func checkCapturePolicy() async throws {
    let window = CaptureWindow(id: 12, pid: getpid() + 1)
    let frame = CGRect(x: -880, y: -130, width: 640, height: 400)
    let mask = CGRect(x: -855.25, y: -110.25, width: 56.5, height: 39.5)
    let crop = CGRect(x: -875, y: -126, width: 128, height: 80)
    let hidden = CaptureElement(window: window, id: 1, bounds: mask.insetBy(dx: -2, dy: -2))
    let visible = CaptureElement(window: window, id: 2, bounds: CGRect(x: -790, y: -110, width: 25, height: 20))
    var scope = CaptureScope(window: window, generation: 1, tab: 42, frame: frame, scale: 2,
                             masks: [mask], elements: [hidden, visible], sensitivity: .safe)
    let gate = WindowCaptureGate(selected: window)
    var serial: UInt64 = 0
    @MainActor func observe() {
        serial += 1
        gate.observe(scope, sequence: serial)
    }
    func image(secret: CGFloat = 0, publicColor: CGFloat = 1) -> CGImage {
        let ctx = CGContext(data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: publicColor, green: publicColor, blue: publicColor, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 800))
        ctx.setFillColor(red: secret, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 50, y: 682, width: 112, height: 78))
        return ctx.makeImage()!
    }
    @MainActor func offer(_ raw: CGImage, refresh: Bool = false) async throws {
        let ticket = gate.begin()!
        observe()
        try await gate.stage(raw, ticket: ticket, crop: crop, speechOnset: refresh)
        observe()
    }
    precondition(gate.begin() == nil)
    observe()
    try await offer(image())
    let first = gate.take(.upload)!
    precondition(first.elements == [visible] && first.cropBounds == crop)
    precondition(gate.take(.upload) == nil)
    precondition(gate.take(.prefill) != nil)
    try await offer(image(secret: 1))
    precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)
    // AX churn behind a mask must not reveal activity through extra deliveries.
    scope.elements = [visible]
    observe()
    try await offer(image(secret: 1))
    precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil, "Masked AX change triggered a delivery")
    scope.elements = [hidden]
    observe()
    try await offer(image(secret: 1))
    precondition(gate.take(.upload)?.elements == [] && gate.take(.prefill)?.elements == [])
    scope.elements = [hidden, visible]
    observe()
    try await offer(image(secret: 1), refresh: true)
    let refreshed = gate.take(.upload)!
    precondition(first.overview == refreshed.overview && first.detail == refreshed.detail)
    try checkMask(first.overview, width: 1024, height: 640, x: 70, y: 55)
    try checkMask(first.detail!, width: 256, height: 160, x: 65, y: 60)
    try await offer(image(publicColor: 0.5))
    precondition(gate.take(.upload) != nil)
    scope.tab += 1
    observe()
    precondition(gate.take(.prefill) == nil)
    for risk in [CaptureSensitivity.credential, .paymentAuthentication, .unknown, .protectedTab] {
        try await offer(image())
        let inFlight = gate.begin()!
        scope.sensitivity = risk
        observe()
        precondition(gate.begin() == nil && gate.take(.prefill) == nil && gate.take(.upload) == nil)
        scope.sensitivity = .safe
        observe()
        precondition(gate.begin() == nil)
        gate.requestResume()
        gate.observe(scope, sequence: serial) // replayed observation
        precondition(gate.begin() == nil)
        observe()
        precondition(gate.begin() != nil)
        try await gate.stage(image(), ticket: inFlight, crop: crop, speechOnset: true)
        observe()
        precondition(gate.take(.upload) == nil)
    }
    // Invalidate both lanes even when the policy returns to its previous value.
    let good = scope
    for change in 0..<5 {
        try await offer(image(), refresh: true)
        switch change {
        case 0: scope.tab += 1
        case 1: scope.frame.origin.x -= 1
        case 2: scope.masks.append(visible.bounds)
        case 3: scope.elements = []
        default: scope.scale = 1
        }
        observe()
        scope = good
        observe()
        precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)
    }
    let wrong = CaptureWindow(id: window.id + 1, pid: window.pid)
    for change in 0..<6 {
        try await offer(image(), refresh: true)
        switch change {
        case 0: scope.window = wrong
        case 1: scope.window = CaptureWindow(id: window.id, pid: getpid())
        case 2: scope.elements = [CaptureElement(window: wrong, id: 1, bounds: visible.bounds)]
        case 3: scope.masks = [.null]
        case 4: scope.elements = [CaptureElement(window: window, id: 1, bounds: .zero)]
        default: scope.masks = [CGRect(x: 0, y: 0, width: -1, height: 20)]
        }
        observe()
        precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil && gate.begin() == nil)
        scope = good
        gate.requestResume()
        observe()
    }

    // Both a mismatched source image and an out-of-window crop must fail.
    for badCrop in [false, true] {
        let ticket = gate.begin()!
        observe()
        let raw = image()
        let source = badCrop ? raw : raw.cropping(to: CGRect(x: 0, y: 0, width: 640, height: 400))!
        do {
            try await gate.stage(source, ticket: ticket, crop: badCrop ? .zero : crop, speechOnset: true)
            preconditionFailure("Unexpected geometry accepted")
        } catch {
            observe()
            precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)
        }
    }

    let previous = gate.begin()!
    scope.generation += 1
    observe()
    try await gate.stage(image(), ticket: previous, crop: nil, speechOnset: false)
    observe()
    precondition(gate.take(.upload) == nil)
    let current = gate.begin()!
    observe()
    try await gate.stage(image(), ticket: current, crop: nil, speechOnset: false)
    precondition(gate.take(.upload) == nil) // No final observation yet.
    observe()
    let noCrop = gate.take(.upload)!
    precondition(noCrop.detail == nil && noCrop.cropBounds == nil)
    // A stale policy reader with a later completion time cannot roll back generation.
    scope.generation -= 1
    observe()
    precondition(gate.begin() == nil && gate.take(.prefill) == nil)
    print("Capture privacy, deduplication and handoff checks passed")
}

private func checkMask(_ jpeg: Data, width: Int, height: Int, x: Int, y: Int) throws {
    let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    precondition(image.width == width && image.height == height)
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
    precondition(pixels[y * width + x] < 4 && pixels[(height - 2) * width + x] > 250)
}
