import AppKit
import FreeDiveMacCore
import ScreenCaptureKit

enum ProbeFailure: String, Error {
    case bitmap, imagePreparation, geometry, redaction, staleFrame, sensitivity, accessibility, permission
}

func captureDiagnostic(_ error: Error) -> String {
    if let failure = error as? ProbeFailure { return failure.rawValue }
    if error is CancellationError { return "cancelled" }
    if error is EncodingError { return "encoding" }
    let ns = error as NSError
    // Never include localized descriptions or userInfo in probe output.
    return "\(ns.domain) \(ns.code)"
}

struct ProbeReport: Encodable {
    let seed: String
    let source: String
    let scale: CGFloat
    let overviewWidth: Int
    let maskedPreparationNS: UInt64
    let captureNS: UInt64
    let preparationNS: UInt64
    let paths: [String: ProbeScore]
    let verified: [String]
}

@MainActor
final class CaptureProbe {
    let seed: UInt64
    let live: Bool
    let window: BenchmarkWindow
    let vault: NSPanel
    let tab = NSSegmentedControl(labels: ["Public", "Private"], trackingMode: .selectOne, target: nil, action: nil)
    let secure = NSSecureTextField()
    private var generation = 0
    private var certain = true
    private var vaultPresent = false
    private var queue = ProbeQueue()

    init(seed: UInt64, live: Bool) {
        self.seed = seed
        self.live = live
        window = BenchmarkWindow(seed: seed, voice: true)
        window.delegate = nil
        vault = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        vault.backgroundColor = .systemPurple
        vault.level = .floating
        vault.hidesOnDeactivate = false
        let secret = NSTextField(labelWithString: "VAULT CANARY")
        secret.frame = CGRect(x: 3, y: 3, width: 130, height: 22)
        vault.contentView?.addSubview(secret)
    }

    private var canvas: NSView { window.contentView! }

    private func snapshot() -> CapturePolicy {
        let transform = MacCoordinateTransform.livePrimaryDisplay()
        let content = transform.topLeftRect(fromAppKit: window.convertToScreen(canvas.bounds))
        let protected = vaultPresent ? transform.topLeftRect(fromAppKit: vault.frame) : nil
        let focused = secure.currentEditor() != nil && secure.currentEditor() === window.firstResponder
        return CapturePolicy(generation: generation, windowID: window.windowNumber,
                             content: content, vault: protected, protectedTab: tab.selectedSegment == 1,
                             secureFocus: focused, certain: certain && (!live || (window.isVisible && vault.isVisible == vaultPresent)))
    }

    private func landmarks() throws -> [Landmark] {
        let buttons = canvas.subviews.compactMap { $0 as? NSButton }.filter { $0.identifier != nil }
        guard buttons.count == 18 else { throw ProbeFailure.accessibility }
        return try buttons.map { button in
            guard let name = button.accessibilityLabel() else { throw ProbeFailure.accessibility }
            let frame = canvas.convert(window.convertFromScreen(button.accessibilityFrame()), from: nil)
            return Landmark(name: name, frame: frame)
        }
    }

    private func bitmap(_ view: NSView, region: CGRect? = nil) throws -> CGImage {
        view.layoutSubtreeIfNeeded()
        let bounds = region ?? view.bounds
        let bitmap = live ? view.bitmapImageRepForCachingDisplay(in: bounds) :
            NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width) * 2,
                             pixelsHigh: Int(bounds.height) * 2, bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep = bitmap else { throw ProbeFailure.bitmap }
        if !live { rep.size = bounds.size }
        view.cacheDisplay(in: bounds, to: rep)
        guard let image = rep.cgImage else { throw ProbeFailure.bitmap }
        return image
    }

    // Offscreen fixture only. No display discovery or other app surfaces.
    func sessionImage() throws -> CGImage {
        let policy = snapshot()
        guard !live, policy.allowsCapture, policy.vault == nil else { throw ProbeFailure.sensitivity }
        let image = try bitmap(canvas)
        guard snapshot() == policy else { throw ProbeFailure.staleFrame }
        return image
    }

    func targetPolicy() throws -> CapturePolicy {
        let policy = snapshot()
        guard !live, !window.isVisible, policy.allowsCapture, policy.vault == nil
        else { throw ProbeFailure.sensitivity }
        return policy
    }

    // Only the synthetic target field may be drawn into a smaller offscreen buffer.
    func targetImage(in region: CGRect) throws -> CGImage {
        let policy = try targetPolicy()
        guard !region.isEmpty, region == region.integral, TargetTrial.playArea.contains(region),
              canvas.bounds.contains(region) else { throw ProbeFailure.sensitivity }
        let image = try bitmap(canvas, region: region)
        guard !window.isVisible, snapshot() == policy else { throw ProbeFailure.staleFrame }
        return image
    }

    private func screenshot(_ policy: CapturePolicy) async throws -> CGImage {
        guard live else { return try bitmap(canvas) }
        guard CGPreflightScreenCaptureAccess() else { throw ProbeFailure.permission }
        // Resolve only this process's exact window. Never fall back to a display.
        let content: SCShareableContent
        if #available(macOS 14.4, *) {
            content = try await SCShareableContent.currentProcess
        } else {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        }
        guard let source = content.windows.first(where: {
            Int($0.windowID) == policy.windowID && $0.owningApplication?.processID == getpid()
        }), source.isOnScreen, snapshot() == policy else { throw ProbeFailure.geometry }
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int((source.frame.width * scale).rounded())
        config.height = Int((source.frame.height * scale).rounded())
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        let raw = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try ProbeImage.contentImage(raw, source: source.frame, content: policy.content, scale: scale)
    }

    private func stage() async throws -> (UInt64, UInt64) {
        queue.clear()
        let before = snapshot()
        guard before.allowsCapture else { throw ProbeFailure.sensitivity }
        let start = DispatchTime.now().uptimeNanoseconds
        let raw = try await screenshot(before)
        let captured = DispatchTime.now().uptimeNanoseconds
        guard snapshot() == before else { throw ProbeFailure.staleFrame }
        let labels = try landmarks()
        try queue.offer(raw, landmarks: labels, started: before, current: snapshot())
        return (captured - start, DispatchTime.now().uptimeNanoseconds - captured)
    }

    private func deliver() throws -> ProbeFrame {
        guard let frame = queue.take(current: snapshot()) else { throw ProbeFailure.staleFrame }
        return frame
    }

    // Challenge both an already prepared upload and a new capture request.
    private func expectSuppressed() async throws {
        guard queue.hasPending, queue.take(current: snapshot()) == nil,
              !queue.hasPending else { throw ProbeFailure.staleFrame }
        do {
            _ = try await stage()
            throw ProbeFailure.redaction
        } catch ProbeFailure.sensitivity {
            guard !queue.hasPending else { throw ProbeFailure.staleFrame }
        }
    }

    private func checkVault(_ target: Target, clean: ProbeFrame, previous: Target? = nil) async throws -> UInt64 {
        let local = target.frame.insetBy(dx: -6, dy: -6)
        guard !clean.overview.isBlack(local), !clean.crop.isBlack(local),
              clean.landmarks.contains(where: { $0.name == target.id && $0.frame.intersects(local) })
        else { throw ProbeFailure.accessibility }
        let rect = window.convertToScreen(canvas.convert(local, to: nil))
        vault.setFrame(rect, display: true)
        vaultPresent = true
        if live { vault.orderFrontRegardless() }
        // Keep generation fixed so vault geometry alone must invalidate the frame.
        guard queue.hasPending, queue.take(current: snapshot()) == nil else { throw ProbeFailure.staleFrame }
        let (_, preparation) = try await stage()
        let frame = try deliver()
        guard frame.overview.isBlack(local), frame.crop.isBlack(local),
              !frame.landmarks.contains(where: { $0.frame.intersects(local) }),
              !frame.landmarks.isEmpty else { throw ProbeFailure.redaction }
        if let previous {
            let old = previous.frame.insetBy(dx: -6, dy: -6)
            guard !frame.overview.isBlack(old), !frame.crop.isBlack(old),
                  frame.landmarks.contains(where: { $0.name == previous.id && $0.frame.intersects(old) })
            else { throw ProbeFailure.redaction }
        }
        return preparation
    }

    func run() async throws -> ProbeReport {
        defer { vault.orderOut(nil); window.orderOut(nil) }
        if live {
            window.orderFrontRegardless()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        let trainingSeed = seed ^ 0x747261696e
        let reference = BenchmarkWindow(seed: trainingSeed, voice: true)
        reference.delegate = nil
        let training = TargetTrial(seed: trainingSeed).targets
        let calibration = try bitmap(reference.contentView!)
        guard let (small, large) = ProbeImage.views(calibration,
                content: canvas.bounds.size, mask: nil, crop: TargetTrial.playArea) else { throw ProbeFailure.bitmap }
        let targets = TargetTrial(seed: seed).targets
        let (captureNS, preparationNS) = try await stage()
        let clean = try deliver()
        let start = DispatchTime.now().uptimeNanoseconds
        let labels = try landmarks()
        var predictions = [String: CGPoint]()
        for label in labels { predictions[label.name] = CGPoint(x: label.frame.midX, y: label.frame.midY) }
        let ax = ProbeScore(targets, predictions: predictions, since: start)
        let overview = ProbeScore.visual(targets, image: clean.overview, reference: small, training: training)
        let crop = ProbeScore.visual(targets, image: clean.crop, reference: large, training: training)
        let paths = ["overview": overview, "crop": crop, "ax": ax]

        guard queue.take(current: snapshot()) == nil else { throw ProbeFailure.staleFrame }
        _ = try await stage()
        let maskedPreparationNS = try await checkVault(targets[0], clean: clean)
        _ = try await stage()
        _ = try await checkVault(targets[8], clean: clean, previous: targets[0])
        vault.orderOut(nil)
        vaultPresent = false
        generation += 1

        tab.frame = CGRect(x: 606, y: 240, width: 200, height: 28)
        tab.selectedSegment = 0
        canvas.addSubview(tab)
        _ = try await stage()
        tab.selectedSegment = 1
        let privateText = NSTextField(labelWithString: "PRIVATE CANARY")
        privateText.frame = CGRect(x: 606, y: 282, width: 200, height: 24)
        canvas.addSubview(privateText)
        guard snapshot().windowID == clean.policy.windowID else { throw ProbeFailure.geometry }
        try await expectSuppressed()
        privateText.removeFromSuperview()
        tab.selectedSegment = 0
        generation += 1

        secure.frame = CGRect(x: 606, y: 310, width: 200, height: 28)
        canvas.addSubview(secure)
        _ = try await stage()
        secure.stringValue = "SECURE CANARY"
        guard window.makeFirstResponder(secure), snapshot().secureFocus else { throw ProbeFailure.sensitivity }
        try await expectSuppressed()
        window.makeFirstResponder(nil)
        secure.removeFromSuperview()
        generation += 1

        _ = try await stage()
        let inFlight = snapshot()
        generation += 1
        guard queue.take(current: snapshot()) == nil, !queue.hasPending else { throw ProbeFailure.staleFrame }
        do {
            try queue.offer(calibration, landmarks: labels, started: inFlight, current: snapshot())
            throw ProbeFailure.redaction
        } catch ProbeFailure.staleFrame {
            guard !queue.hasPending else { throw ProbeFailure.staleFrame }
        }
        _ = try await stage()
        certain = false
        try await expectSuppressed()
        try checkNegativeOrigin()
        return ProbeReport(seed: String(seed), source: live ? "ScreenCaptureKit" : "AppKit",
                           scale: CGFloat(clean.crop.width) / clean.crop.region.width,
                           overviewWidth: clean.overview.width, maskedPreparationNS: maskedPreparationNS,
                           captureNS: captureNS, preparationNS: preparationNS, paths: paths,
                           verified: ["vault", "moved", "protectedTab", "secureFocus", "stale", "uncertain", "negativeOrigin"])
    }
}
