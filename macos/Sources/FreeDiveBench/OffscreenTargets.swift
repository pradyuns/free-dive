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
    guard let (_, original) = locate(label, in: window),
          try await !click("Absent", state: state, window: window, trace: trace, options: options),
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

@MainActor
private func measure(seed: UInt64, render: Bool, options: SessionOptions) async throws -> [String] {
    let trace = SessionTrace(seed: seed, task: render ? "render_ax" : "ax")
    let probe = CaptureProbe(seed: seed, live: false)
    let window = probe.window
    window.prepareSession(nil, boardTask: false)
    var commands = [String]()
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
        if render {
            try autoreleasepool {
                let image = try probe.sessionImage()
                guard let size = window.contentView?.bounds.size,
                      image.width == Int(size.width) * 2, image.height == Int(size.height) * 2
                else { throw ProbeFailure.bitmap }
            }
        }
        guard try await click(label, state: state, window: window, trace: trace, options: options)
        else { throw ProbeFailure.accessibility }
        let end = DispatchTime.now().uptimeNanoseconds
        trace.emit("verified", ["elapsed_ns": end - ready], at: end)
    }
    trace.emit("batch", ["wall_ns": DispatchTime.now().uptimeNanoseconds - start])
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
            for seed in UInt64(42)...71 {
                let renderFirst = seed.isMultiple(of: 2)
                let first = try await measure(seed: seed, render: renderFirst, options: options)
                let second = try await measure(seed: seed, render: !renderFirst, options: options)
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
