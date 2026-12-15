import CoreGraphics
import Foundation
import FreeDiveMacCore
import ImageIO

// Only synthetic images and typed, value-free AX evidence enter this test.
@MainActor
func checkCapturePolicy() async throws {
    try await checkOverviewMaskEdges()
    try await checkOverviewSizing()
    let window = CaptureWindow(id: 12, pid: getpid() + 1)
    let frame = CGRect(x: -880, y: -130, width: 640, height: 400)
    let mask = CGRect(x: -855.25, y: -110.25, width: 56.5, height: 39.5)
    let crop = CGRect(x: -875, y: -126, width: 128, height: 80)
    let hidden = CaptureElement(window: window, id: 1, bounds: mask.insetBy(dx: -2, dy: -2))
    let visible = CaptureElement(window: window, id: 2, bounds: CGRect(x: -790, y: -110, width: 25, height: 20))
    var scope = CaptureScope(window: window, generation: 1, tab: 42, frame: frame, scale: 2,
                             masks: [mask], elements: [hidden, visible], sensitivity: .safe)
    var own = scope
    own.window = CaptureWindow(id: window.id, pid: getpid())
    own.elements = []
    let ownGate = WindowCaptureGate(selected: own.window)
    ownGate.observe(own, sequence: 1)
    precondition(ownGate.begin() == nil)

    let gate = WindowCaptureGate(selected: window)
    var serial: UInt64 = 0
    @MainActor func observe() {
        serial += 1
        gate.observe(scope, sequence: serial)
    }
    func image(secret: CGFloat = 0, publicColor: CGFloat = 1,
               pixels: CGRect = CGRect(x: 50, y: 682, width: 112, height: 78)) -> CGImage {
        let ctx = CGContext(data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: publicColor, green: publicColor, blue: publicColor, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 800))
        ctx.setFillColor(red: secret, green: 0, blue: 0, alpha: 1)
        ctx.fill(pixels)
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
    // A scope change must reset both delivery histories even for identical pixels.
    try await offer(image(publicColor: 0.5))
    precondition(gate.take(.upload) != nil && gate.take(.prefill) != nil)
    scope.tab += 1
    observe()
    try await offer(image(publicColor: 0.5))
    precondition(gate.take(.upload) != nil && gate.take(.prefill) != nil)

    scope.sensitivity = .credential
    observe()
    gate.requestResume()
    observe() // Still private. This consumes the resume request.
    scope.sensitivity = .safe
    observe()
    precondition(gate.begin() == nil)
    gate.requestResume()
    observe()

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
    for change in 0..<7 {
        try await offer(image(), refresh: true)
        switch change {
        case 0: scope.window = wrong
        case 1: scope.window = CaptureWindow(id: window.id, pid: getpid())
        case 2: scope.elements = [CaptureElement(window: wrong, id: 1, bounds: visible.bounds)]
        case 3: scope.masks = [.null]
        case 4: scope.elements = [CaptureElement(window: window, id: 1, bounds: .zero)]
        case 5: scope.elements = [CaptureElement(window: window, id: 1, bounds: frame.offsetBy(dx: 1, dy: 0))]
        default: scope.masks = [CGRect(x: 0, y: 0, width: -1, height: 20)]
        }
        observe()
        precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil && gate.begin() == nil)
        scope = good
        gate.requestResume()
        observe()
    }

    // At 2x the mask spans x=50.99998...61.00002. Even the tiny overlaps
    // with columns 50 and 61 must be painted before overview resampling.
    scope.masks = [CGRect(x: frame.minX + 25.49999, y: frame.minY + 20,
                          width: 5.00002, height: 40)]
    observe()
    let stripe = CGRect(x: 50, y: 680, width: 12, height: 80)
    try await offer(image(publicColor: 0, pixels: stripe), refresh: true)
    let black = gate.take(.upload)!
    try await offer(image(secret: 1, publicColor: 0, pixels: stripe), refresh: true)
    let red = gate.take(.upload)!
    precondition(black.overview == red.overview && black.detail == red.detail, "Fractional mask leaked")

    // Simulate a mask arriving during acquisition and each off-main operation.
    for point: WindowCaptureGate.StageCheckpoint? in [nil, .prepared, .encoded] {
        scope.masks = []
        observe()
        let ticket = gate.begin()!
        if point == nil { scope.masks = [mask] }
        observe()
        var encoded = false
        try await gate.stage(image(), ticket: ticket, crop: crop, speechOnset: true) { phase in
            if phase == .encoded { encoded = true }
            if phase == point {
                scope.masks = [mask]
                observe()
            }
        }
        precondition(encoded == (point == .encoded))
        observe()
        precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)
    }
    scope = good
    observe()
    let early = gate.begin()!
    try await gate.stage(image(), ticket: early, crop: crop, speechOnset: true)
    observe()
    precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)

    // Invalid detail requests skip the entire attempt, including any prior queue.
    let wide = CGRect(x: frame.minX, y: frame.minY, width: 1100, height: 80)
    scope.frame.size.width = 1100
    observe()
    let context = CGContext(data: nil, width: 2200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let large = context.makeImage()!
    for bad in [CGRect.zero, crop.offsetBy(dx: -6, dy: 0), wide] {
        let ticket = gate.begin()!
        observe()
        do {
            try await gate.stage(large, ticket: ticket, crop: bad, speechOnset: true)
            preconditionFailure("Unexpected crop accepted")
        } catch {
            precondition(gate.skipIfRecoverable(error, ticket: ticket))
        }
        observe()
        precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)
    }
    scope = good
    observe()
    try await offer(image(), refresh: true)
    let cancelled = gate.begin()!
    observe()
    let task = Task { @MainActor in
        do {
            try await gate.stage(image(), ticket: cancelled, crop: crop, speechOnset: true) { phase in
                if phase == .encoded { withUnsafeCurrentTask { $0?.cancel() } }
            }
            preconditionFailure("Cancelled frame staged")
        } catch {
            precondition(gate.skipIfRecoverable(error, ticket: cancelled))
        }
    }
    await task.value
    observe()
    precondition(gate.take(.upload) == nil && gate.take(.prefill) == nil)
    try await offer(image(), refresh: true)
    precondition(gate.take(.upload) != nil && gate.take(.prefill) != nil)

    let interrupted = gate.begin()!
    gate.suspend()
    precondition(!gate.skipIfRecoverable(CancellationError(), ticket: interrupted))
    observe()
    precondition(gate.begin() == nil)
    gate.requestResume()
    observe()

    // A source mismatch wins even if the requested crop is also invalid.
    let mismatch = gate.begin()!
    observe()
    do {
        try await gate.stage(large, ticket: mismatch, crop: .zero, speechOnset: true)
        preconditionFailure("Unexpected source accepted")
    } catch {
        precondition(!gate.skipIfRecoverable(error, ticket: mismatch))
    }
    observe()
    precondition(gate.begin() == nil)
    gate.requestResume()
    observe()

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
    let pixels = grayscalePixels(jpeg, width: width, height: height)
    precondition(pixels[y * width + x] < 4 && pixels[(height - 2) * width + x] > 250)
}

private func grayscalePixels(_ jpeg: Data, width: Int, height: Int) -> [UInt8] {
    let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    precondition(image.width == width && image.height == height)
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
    return withExtendedLifetime(ctx) { Array(UnsafeBufferPointer(start: pixels, count: width * height)) }
}

@MainActor
private func checkOverviewMaskEdges() async throws {
    // Both sizing modes halve this 2x image. Insetting by one native pixel
    // leaves each edge column half white before the overview mask is painted.
    let window = CaptureWindow(id: 14, pid: getpid() + 1)
    let frame = CGRect(x: 0, y: 0, width: 1024, height: 128)
    let ctx = CGContext(data: nil, width: 2048, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 2048, height: 256))
    let white = ctx.makeImage()!
    let aligned = CGRect(x: 64, y: 32, width: 32, height: 64)

    for sizing in [OverviewSizing.logicalPoints, .compact] {
        @MainActor func middleRow(mask: CGRect) async throws -> [UInt8] {
            let scope = CaptureScope(window: window, generation: 1, tab: 42, frame: frame, scale: 2,
                                     masks: [mask], elements: [], sensitivity: .safe)
            let gate = WindowCaptureGate(selected: window, overviewSizing: sizing)
            gate.observe(scope, sequence: 1)
            let ticket = gate.begin()!
            gate.observe(scope, sequence: 2)
            try await gate.stage(white, ticket: ticket, crop: nil, speechOnset: false)
            gate.observe(scope, sequence: 3)
            let pixels = grayscalePixels(gate.take(.upload)!.overview, width: 1024, height: 128)
            return Array(pixels[(64 * 1024)..<(65 * 1024)])
        }

        let full = try await middleRow(mask: aligned)
        let inset = try await middleRow(mask: aligned.insetBy(dx: 0.5, dy: 0))
        // Both masks round out to columns 64...95. Allow for JPEG variation.
        for (edge, outside) in [(64, 63), (95, 96)] {
            precondition(full[edge] < 32 && abs(Int(inset[edge]) - Int(full[edge])) < 32,
                         "\(sizing) failed to repaint masked column \(edge) after resizing")
            precondition(full[outside] > 192 && inset[outside] > 192,
                         "\(sizing) obscured public column \(outside)")
        }
    }
}

@MainActor
private func checkOverviewSizing() async throws {
    let window = CaptureWindow(id: 13, pid: getpid() + 1)
    let bounds = CGRect(x: -1200, y: -650, width: 864, height: 566)
    let mask = CGRect(x: -1175.25, y: -630.25, width: 56.5, height: 39.5)
    let crop = CGRect(x: -1195, y: -646, width: 128, height: 80)
    var scope = CaptureScope(window: window, generation: 1, tab: 42, frame: bounds, scale: 2,
                             masks: [mask], elements: [], sensitivity: .safe)
    func image(secret: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: 1728, height: 1132, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1728, height: 1132))
        ctx.setFillColor(red: secret, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 49, y: 1013, width: 114, height: 80))
        return ctx.makeImage()!
    }
    var serial: UInt64 = 0
    @MainActor func observe(_ gate: WindowCaptureGate) {
        serial += 1
        gate.observe(scope, sequence: serial)
    }
    @MainActor func offer(_ gate: WindowCaptureGate, secret: CGFloat, refresh: Bool = false) async throws {
        observe(gate)
        let ticket = gate.begin()!
        observe(gate)
        try await gate.stage(image(secret: secret), ticket: ticket, crop: crop, speechOnset: refresh)
        observe(gate)
    }

    let compact = WindowCaptureGate(selected: window)
    try await offer(compact, secret: 0)
    let original = compact.take(.upload)!
    try checkMask(original.overview, width: 1024, height: 670, x: 55, y: 45)

    let gate = WindowCaptureGate(selected: window, overviewSizing: .logicalPoints)
    try await offer(gate, secret: 0)
    let first = gate.take(.upload)!
    precondition(first.windowBounds == bounds && first.cropBounds == crop && first.detail == original.detail)
    try checkMask(first.overview, width: 864, height: 566, x: 45, y: 35)
    try checkMask(first.detail!, width: 256, height: 160, x: 65, y: 60)
    try await offer(gate, secret: 1)
    precondition(gate.take(.upload) == nil && gate.take(.prefill)?.overview == first.overview)
    try await offer(gate, secret: 1, refresh: true)
    precondition(gate.take(.upload)?.overview == first.overview)

    for change in 0..<5 {
        let good = scope
        switch change {
        case 0: scope.frame.origin.x += 0.5
        case 1: scope.frame.size.height += 0.25
        case 2: scope.scale = 1.5
        case 3: scope.scale = 0.5
        default: scope.frame.size.width = 9000
        }
        observe(gate)
        precondition(gate.isSuspended && gate.begin() == nil && gate.take(.prefill) == nil)
        scope = good
        observe(gate)
        precondition(gate.begin() == nil)
        gate.requestResume()
        try await offer(gate, secret: 0)
        precondition(gate.take(.upload) != nil)
    }

    // At 1x a wide window must retain its full extent beyond the compact cap.
    scope.scale = 1
    scope.frame.size = CGSize(width: 1728, height: 1132)
    try await offer(gate, secret: 0)
    try checkMask(gate.take(.upload)!.overview, width: 1728, height: 1132, x: 45, y: 35)
}
