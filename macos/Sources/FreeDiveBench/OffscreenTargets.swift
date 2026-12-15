import AppKit

@MainActor
private func locate(_ label: String, in window: NSWindow) -> (NSButton, CGRect)? {
    guard !label.isEmpty, !window.isVisible, let view = window.contentView else { return nil }
    view.layoutSubtreeIfNeeded()
    let matches = view.subviews.compactMap { $0 as? NSButton }.filter {
        $0.isEnabled && !$0.isHidden && $0.accessibilityLabel() == label
    }
    guard matches.count == 1, let button = matches.first else { return nil }
    let rect = view.convert(window.convertFromScreen(button.accessibilityFrame()), from: nil)
    guard !rect.isEmpty, view.bounds.contains(rect) else { return nil }
    return (button, rect)
}

@MainActor
private func click(_ label: String, state: Int, window: BenchmarkWindow,
                   trace: SessionTrace, options: SessionOptions,
                   beforeDispatch: (NSButton) -> Void = { _ in }) async throws -> Bool {
    guard let (button, rect) = locate(label, in: window) else { return false }
    beforeDispatch(button)
    guard !window.isVisible, window.sessionState == state,
          button.window === window, button.isEnabled, !button.isHidden,
          button.accessibilityLabel() == label,
          window.contentView?.convert(window.convertFromScreen(button.accessibilityFrame()), from: nil) == rect
    else { return false }
    let point = CGPoint(x: rect.midX, y: rect.midY)
    // apply uses performClick and requires the fixture hit counter to increase by one.
    guard await window.apply(.click(point), trace: trace, options: options) == nil,
          window.sessionState == state + 1 else { throw ProbeFailure.accessibility }
    return true
}

@MainActor
private func checkRejections(_ options: SessionOptions) async throws {
    let probe = CaptureProbe(seed: 42, live: false)
    let window = probe.window
    window.prepareSession(nil, boardTask: false)
    let trace = SessionTrace(seed: 42, task: "controls")
    let label = String(window.instruction.dropFirst("Click ".count))
    let state = window.sessionState
    do {
        _ = try measuredRender(probe, state: state + 1, command: window.instruction)
        throw ProbeFailure.accessibility
    } catch ProbeFailure.staleFrame {}
    // Supply a stale round token with identity, geometry and label unchanged.
    guard try await !click(label, state: state + 1, window: window, trace: trace, options: options),
          let (target, original) = locate(label, in: window),
          try await !click(label, state: state, window: window, trace: trace, options: options,
                           beforeDispatch: { $0.setAccessibilityLabel("Changed") })
    else { throw ProbeFailure.staleFrame }
    target.setAccessibilityLabel(label)
    guard try await !click(label, state: state, window: window, trace: trace, options: options,
                           beforeDispatch: { $0.isEnabled = false })
    else { throw ProbeFailure.staleFrame }
    target.isEnabled = true
    guard try await !click(label, state: state, window: window, trace: trace, options: options,
                           beforeDispatch: { $0.isHidden = true })
    else { throw ProbeFailure.staleFrame }
    target.isHidden = false
    guard try await !click("Absent", state: state, window: window, trace: trace, options: options),
          try await !click(label, state: state, window: window, trace: trace, options: options,
                           beforeDispatch: { $0.frame.origin.x -= $0.frame.width }),
          let (_, moved) = locate(label, in: window), !moved.contains(CGPoint(x: original.midX, y: original.midY))
    else { throw ProbeFailure.staleFrame }
    let duplicate = NSButton(frame: original)
    duplicate.setAccessibilityLabel(label)
    window.contentView?.addSubview(duplicate)
    guard try await !click(label, state: state, window: window, trace: trace, options: options),
          window.sessionState == state else { throw ProbeFailure.accessibility }
    trace.emit("rejections_verified")
}

// Inspect only the moving play field, never the instruction or hit counter.
// Keep the sampled bytes in memory so even nonconsecutive replays fail.
private func checkPixels(_ image: CGImage, seen: inout Set<Data>) throws {
    let area = TargetTrial.playArea
    let width = Int(area.width) / 4, height = Int(area.height) / 4
    guard let space = image.colorSpace, space.model == .rgb,
          let field = image.cropping(to: area.applying(CGAffineTransform(scaleX: 2, y: 2)))
    else { throw ProbeFailure.bitmap }
    var pixels = Data(count: width * height * 4)
    try pixels.withUnsafeMutableBytes { bytes in
        guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ProbeFailure.bitmap }
        context.interpolationQuality = .none
        context.draw(field, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    // A blank buffer has no contrast. Stop scanning as soon as we find ink.
    let contrast = pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        var low = UInt8.max, high = UInt8.min
        for index in stride(from: 1, to: bytes.count, by: 4) {
            let pixel = bytes[index] // green, ignoring alpha
            low = min(low, pixel)
            high = max(high, pixel)
            if high - low > 64 { return true }
        }
        return false
    }
    guard contrast, seen.insert(pixels).inserted else { throw ProbeFailure.staleFrame }
}

@MainActor
private func measuredRender(_ probe: CaptureProbe, state: Int, command: String) throws
    -> (image: CGImage, start: UInt64, end: UInt64) {
    let window = probe.window
    func matchesRequest() -> Bool {
        !window.isVisible && window.sessionState == state && window.instruction == command
    }
    return try autoreleasepool {
        guard matchesRequest() else { throw ProbeFailure.staleFrame }
        let start = DispatchTime.now().uptimeNanoseconds
        let image = try probe.sessionImage()
        let end = DispatchTime.now().uptimeNanoseconds
        guard matchesRequest() else { throw ProbeFailure.staleFrame }
        guard let size = window.contentView?.bounds.size,
              image.width == Int(size.width) * 2, image.height == Int(size.height) * 2
        else { throw ProbeFailure.bitmap }
        return (image, start, end)
    }
}

@MainActor
private func measure(seed: UInt64, render: Bool, options: SessionOptions,
                     seen: inout Set<Data>) async throws -> [String] {
    let trace = SessionTrace(seed: seed, task: render ? "render_ax" : "ax")
    let probe = CaptureProbe(seed: seed, live: false)
    let window = probe.window
    window.prepareSession(nil, boardTask: false)
    var commands = [String]()
    var validationNS: UInt64 = 0
    let start = DispatchTime.now().uptimeNanoseconds
    for step in 0..<10 {
        trace.step = step
        trace.frame = step + 1
        let state = window.sessionState
        let command = window.instruction
        guard command.hasPrefix("Click "), !window.isVisible else { throw ProbeFailure.accessibility }
        commands.append(command)
        let label = String(command.dropFirst("Click ".count))
        let ready = DispatchTime.now().uptimeNanoseconds
        let frame = render ? try measuredRender(probe, state: state, command: command) : nil
        guard try await click(label, state: state, window: window, trace: trace, options: options)
        else { throw ProbeFailure.accessibility }
        let end = DispatchTime.now().uptimeNanoseconds
        var fields = ["start_ns": ready, "elapsed_ns": end - ready]
        if let frame {
            try checkPixels(frame.image, seen: &seen)
            validationNS += DispatchTime.now().uptimeNanoseconds - end
            fields["render_start_ns"] = frame.start
            fields["render_end_ns"] = frame.end
        }
        trace.emit("verified", fields, at: end)
    }
    trace.emit("batch", ["wall_ns": DispatchTime.now().uptimeNanoseconds - start, "validation_ns": validationNS])
    return commands
}

@MainActor
func runOffscreenTargets() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        do {
            let options = try SessionOptions([])
            try await checkRejections(options)
            var seen = Set<Data>()
            for seed in UInt64(42)...71 {
                let renderFirst = seed.isMultiple(of: 2)
                let first = try await measure(seed: seed, render: renderFirst, options: options, seen: &seen)
                let second = try await measure(seed: seed, render: !renderFirst, options: options, seen: &seen)
                guard first == second else { throw ProbeFailure.staleFrame }
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Offscreen targets failed: \(captureDiagnostic(error))\n".utf8))
            exit(1)
        }
    }
    app.run()
    exit(1)
}
