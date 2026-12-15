import AppKit

// Only calibration sees a TargetTrial. Evaluation supplies a command and pixels.
private struct Templates {
    let names: [String]
    let glyphs: [Glyph]

    @MainActor init() throws {
        let seed: UInt64 = 0x747261696e
        let targets = TargetTrial(seed: seed).targets
        let probe = CaptureProbe(seed: seed, live: false)
        probe.window.prepareSession(nil, boardTask: false)
        let samples = try readGlyphs(probe, round: 0, command: probe.window.instruction)
        names = targets.map(\.id)
        glyphs = try targets.map { target in
            let matches = samples.filter { target.frame.contains($0.center) }
            guard matches.count == 1 else { throw ProbeFailure.imagePreparation }
            return matches[0]
        }
        guard point(names[0], in: samples) != nil else { throw ProbeFailure.imagePreparation }
    }

    func point(_ name: String, in candidates: [Glyph]) -> CGPoint? {
        guard candidates.count == glyphs.count, let requested = names.firstIndex(of: name) else { return nil }
        // Require a one-to-one classification. A duplicate cannot silently replace a missing glyph.
        var predictions = [Int: CGPoint]()
        for candidate in candidates {
            let distances = glyphs.map { candidate.distance($0) }
            guard let best = distances.min(), let index = distances.firstIndex(of: best),
                  distances.lastIndex(of: best) == index, predictions[index] == nil else { return nil }
            predictions[index] = candidate.center
        }
        return predictions[requested]
    }
}

// Keep only play-area samples for this window. Never expose history to the matcher.
private final class FrameHistory {
    var seen = Set<Data>()
}

@MainActor
private func readGlyphs(_ probe: CaptureProbe, round: Int, command: String,
                        history: FrameHistory = FrameHistory(),
                        imageSource: (CGImage) -> CGImage = { $0 },
                        compareWithOverview templates: Templates? = nil,
                        rendered: (UInt64, UInt64) -> Void = { _, _ in }) throws -> [Glyph] {
    try autoreleasepool {
        let frame = try measuredRender(probe, state: round, command: command)
        let image = imageSource(frame.image)
        try checkPixels(image, seen: &history.seen)
        guard let size = probe.window.contentView?.bounds.size,
              let crop = ProbeImage.cropOnly(image, content: size, mask: nil, crop: TargetTrial.playArea)
        else { throw ProbeFailure.bitmap }
        rendered(frame.start, frame.end)
        let glyphs = crop.glyphs()
        if let templates {
            let name = String(command.dropFirst("Click ".count))
            guard let (_, reference) = ProbeImage.views(image, content: size, mask: nil, crop: TargetTrial.playArea),
                  crop.region == reference.region, crop.width == reference.width, crop.height == reference.height,
                  crop.pixels == reference.pixels,
                  let expected = templates.point(name, in: reference.glyphs()),
                  templates.point(name, in: glyphs) == expected else { throw ProbeFailure.imagePreparation }
        }
        return glyphs
    }
}

private enum Arm: String { case hybrid, veto, visual, parity }
private enum Route: String { case ax, fallback, visual }
private enum Outcome: String { case verified, wrong, abstained }

private struct Control: Equatable {
    let button: NSButton
    let label: String
    let frame: CGRect
    let axFrame: CGRect
    let enabled: Bool
}

@MainActor
private func controls(_ window: BenchmarkWindow, beforeLayout: () -> Void = {}) -> [Control] {
    guard !window.isVisible, let view = window.contentView else { return [] }
    beforeLayout()
    view.layoutSubtreeIfNeeded()
    return view.subviews.compactMap { item in
        guard let button = item as? NSButton, TargetTrial.playArea.intersects(button.frame) else { return nil }
        return Control(button: button, label: button.accessibilityLabel() ?? "", frame: button.frame,
                       axFrame: view.convert(window.convertFromScreen(button.accessibilityFrame()), from: nil),
                       enabled: button.isEnabled && !button.isHiddenOrHasHiddenAncestor)
    }
}

// Only inspect the selected control. Image-only buttons have a hidden backing title.
@MainActor
private func secondaryEvidence(_ button: NSButton) -> [String] {
    let title = button.imagePosition == .imageOnly ? nil : button.accessibilityTitle()
    return [title, button.accessibilityHelp(), button.toolTip].compactMap { $0 }.filter { !$0.isEmpty }
}

@MainActor
private func attempt(_ probe: CaptureProbe, round: Int, command: String, arm: Arm,
                     templates: Templates, trace: SessionTrace, options: SessionOptions,
                     rendered: (UInt64, UInt64) -> Void = { _, _ in },
                     history: FrameHistory = FrameHistory(),
                     imageSource: (CGImage) -> CGImage = { $0 },
                     beforeDispatch: () -> Void = {}) async throws -> (Route?, Outcome) {
    let window = probe.window
    guard window.sessionState == round, window.instruction == command, command.hasPrefix("Click ")
    else { return (nil, .abstained) }
    let name = String(command.dropFirst("Click ".count))
    let windowFrame = window.frame
    let snapshot = controls(window)
    let labels = snapshot.map(\.label).filter { !$0.isEmpty }
    guard templates.names.contains(name), snapshot.count == templates.names.count,
          Set(labels).count == labels.count, Set(labels).isSubset(of: templates.names)
    else { return (nil, .abstained) }

    let route: Route
    let point: CGPoint
    let axFirst = arm == .hybrid || arm == .veto
    if axFirst, let match = snapshot.first(where: { $0.label == name }) {
        route = .ax
        point = CGPoint(x: match.axFrame.midX, y: match.axFrame.midY)
    } else {
        guard !axFirst || snapshot.contains(where: { $0.label.isEmpty }) else { return (nil, .abstained) }
        route = axFirst ? .fallback : .visual
        let glyphs: [Glyph]
        do {
            glyphs = try readGlyphs(probe, round: round, command: command,
                                    history: history, imageSource: imageSource,
                                    compareWithOverview: arm == .parity ? templates : nil, rendered: rendered)
        } catch ProbeFailure.staleFrame {
            return (route, .abstained)
        }
        guard let prediction = templates.point(name, in: glyphs) else { return (route, .abstained) }
        point = prediction
    }

    // The visual locator never receives control geometry. Check the chosen point only after prediction.
    beforeDispatch()
    let underPoint = snapshot.filter { $0.frame.contains(point) }
    guard window.sessionState == round, window.instruction == command,
          window.frame == windowFrame, controls(window) == snapshot,
          underPoint.count == 1, let target = underPoint.first, target.enabled,
          target.axFrame.contains(point), TargetTrial.playArea.contains(target.frame),
          target.label == name || (target.label.isEmpty && !labels.contains(name))
    else { return (route, .abstained) }
    if arm == .veto, secondaryEvidence(target.button).contains(where: { $0 != name }) {
        return (route, .abstained)
    }
    let error = await window.apply(.click(point), trace: trace, options: options)
    return (route, error == nil && window.sessionState == round + 1 ? .verified : .wrong)
}

@MainActor
private func checkRouting(_ templates: Templates, options: SessionOptions) async throws {
    let trace = SessionTrace(seed: 42, task: "routing_controls")
    var count = 0
    for icon in [false, true] {
        for route in [Route.ax, .fallback, .visual] {
            count += try await checkRejections(templates, options: options, trace: trace, icon: icon, route: route)
        }
    }
    trace.emit("rejections_verified", ["count": count])
}

@MainActor
private func checkRejections(_ templates: Templates, options: SessionOptions, trace: SessionTrace,
                             icon: Bool, route: Route) async throws -> Int {
    var count = 0
    let probe = CaptureProbe(seed: 42, live: false)
    let window = probe.window
    window.prepareSession(nil, boardTask: false)
    // Advance only the setup window via its visible AX name.
    func advance() throws {
        let requested = String(window.instruction.dropFirst("Click ".count))
        guard let button = controls(window).first(where: { $0.label == requested })?.button
        else { throw ProbeFailure.accessibility }
        button.performClick(nil)
    }
    let history = FrameHistory()
    var cached: CGImage?
    if route != .ax {
        _ = try readGlyphs(probe, round: 0, command: window.instruction, history: history,
                           imageSource: { cached = $0; return $0 })
        try advance()
        if !icon { try advance() }
    } else if icon {
        try advance()
    }
    let state = window.sessionState
    let command = window.instruction
    let name = String(command.dropFirst("Click ".count))
    let buttons = controls(window)
    guard let target = buttons.first(where: { $0.label == name })?.button,
          (target.image != nil) == icon,
          let other = buttons.first(where: { $0.label != name && ($0.button.image != nil) == icon })?.button
    else { throw ProbeFailure.accessibility }
    if let cached {
        for control in buttons { control.button.setAccessibilityLabel("") }
        guard controls(window).allSatisfy({ $0.label.isEmpty }) else { throw ProbeFailure.accessibility }
        var replayed = false
        var predicted = false
        let (path, result) = try await attempt(probe, round: state, command: command,
            arm: route == .visual ? .visual : .hybrid, templates: templates, trace: trace, options: options,
            history: history, imageSource: { _ in replayed = true; return cached },
            beforeDispatch: { predicted = true })
        guard replayed, !predicted, path == route, result == .abstained, window.sessionState == state
        else { throw ProbeFailure.staleFrame }
        count += 1
        for control in buttons { control.button.setAccessibilityLabel(control.label) }
    }
    let label = route == .fallback ? "" : name
    target.setAccessibilityLabel(label)

    @MainActor func reject(round: Int? = nil, mutation: (@MainActor () -> Void)? = nil) async throws {
        var reached = false
        let (path, result) = try await attempt(probe, round: round ?? state, command: command,
            arm: route == .visual ? .visual : .hybrid, templates: templates, trace: trace, options: options, beforeDispatch: {
            reached = true
            mutation?()
        })
        guard result == .abstained, window.sessionState == state,
              mutation == nil || (reached && path == route) else { throw ProbeFailure.staleFrame }
        count += 1
    }

    try await reject(round: state + 1)
    try await reject { target.isEnabled = false }
    try await reject()
    target.isEnabled = true
    try await reject { target.isHidden = true }
    try await reject()
    target.isHidden = false
    let frame = target.frame
    try await reject { target.frame.origin.x += 1 }
    target.frame = frame
    try await reject { target.setAccessibilityLabel("Changed") }
    try await reject()
    target.setAccessibilityLabel(label)
    let original = other.accessibilityLabel()
    if route != .fallback {
        other.setAccessibilityLabel(name)
        try await reject()
        other.setAccessibilityLabel(original)
    }
    if route != .ax {
        let title = other.title
        let image = other.image
        if icon { other.image = target.image } else { other.title = target.title }
        try await reject()
        if icon { other.image = image } else { other.title = title }
        // Unique, valid vocabulary, but the predicted glyph has a conflicting label.
        other.setAccessibilityLabel("")
        target.setAccessibilityLabel(original)
        try await reject()
        if route == .visual {
            // A full label swap also conflicts with the predicted point.
            other.setAccessibilityLabel(name)
            try await reject()
        }
    }
    // Exercise known failure modes separately from the no-dispatch controls.
    if route != .visual {
        swapEvidence(route, icon: icon, target: target, other: other, buttons: buttons)
        let kind = icon ? "icon" : "button"
        let failure = SessionTrace(seed: 42, task: "swapped_\(route.rawValue)_\(kind)")
        let (path, result) = try await attempt(probe, round: state, command: command, arm: .hybrid,
            templates: templates, trace: failure, options: options)
        guard path == route, result == .wrong, window.sessionState == state + 1
        else { throw ProbeFailure.accessibility }
        failure.emit("wrong")
    }
    return count
}

@MainActor
private func swapEvidence(_ route: Route, icon: Bool, target: NSButton, other: NSButton, buttons: [Control]) {
    if route == .ax {
        let name = target.accessibilityLabel()
        target.setAccessibilityLabel(other.accessibilityLabel())
        other.setAccessibilityLabel(name)
    } else {
        for control in buttons { control.button.setAccessibilityLabel("") }
        if icon {
            (target.image, other.image) = (other.image, target.image)
        } else {
            (target.title, other.title) = (other.title, target.title)
        }
    }
}

// Match the four baseline swaps, then remove or corrupt the independent icon evidence.
@MainActor
private func checkVeto(_ templates: Templates, options: SessionOptions) async throws {
    for (route, icon, variant, expected) in [
        (Route.ax, false, "swap", Outcome.abstained), (.fallback, false, "swap", .wrong),
        (.ax, true, "swap", .abstained), (.fallback, true, "swap", .abstained),
        (.fallback, true, "missing", .verified), (.fallback, true, "correlated", .wrong)
    ] {
        let probe = CaptureProbe(seed: 42, live: false)
        let window = probe.window
        window.prepareSession(nil, boardTask: false)
        let state = icon ? 1 : (route == .ax ? 0 : 2)
        for _ in 0..<state {
            let request = String(window.instruction.dropFirst("Click ".count))
            guard let button = controls(window).first(where: { $0.label == request })?.button
            else { throw ProbeFailure.accessibility }
            button.performClick(nil)
        }
        let command = window.instruction
        let name = String(command.dropFirst("Click ".count))
        let buttons = controls(window)
        guard let target = buttons.first(where: { $0.label == name })?.button,
              let other = buttons.first(where: { $0.label != name && ($0.button.image != nil) == icon })?.button,
              window.targetHits == state else { throw ProbeFailure.accessibility }
        if variant == "missing" {
            for control in buttons { control.button.setAccessibilityLabel("") }
            target.toolTip = nil
            target.setAccessibilityHelp("")
            guard secondaryEvidence(target).isEmpty else { throw ProbeFailure.accessibility }
        } else {
            swapEvidence(route, icon: icon, target: target, other: other, buttons: buttons)
            if variant == "correlated" {
                other.toolTip = name
                other.setAccessibilityHelp(name)
                guard secondaryEvidence(other).contains(name) else { throw ProbeFailure.accessibility }
            }
        }
        let kind = icon ? "icon" : "button"
        let trace = SessionTrace(seed: 42, task: "veto_\(variant)_\(route.rawValue)_\(kind)")
        let (path, result) = try await attempt(probe, round: state, command: command, arm: .veto,
            templates: templates, trace: trace, options: options)
        let hits = window.targetHits - state
        guard path == route, result == expected, hits == (expected == .verified ? 1 : 0),
              window.sessionState == state + (expected == .abstained ? 0 : 1)
        else { throw ProbeFailure.accessibility }
        trace.emit(result.rawValue, ["hits": hits])
    }
}

// Pair observations outside the locator. Never pass replay data to attempt().
private struct Layout: Equatable {
    let command: String
    let frames: [CGRect]
}

@MainActor
private func batch(seed: UInt64, missing: Int, arm: Arm, templates: Templates,
                   options: SessionOptions) async throws -> [Layout] {
    let probe = CaptureProbe(seed: seed, live: false)
    let window = probe.window
    window.prepareSession(nil, boardTask: false)
    let trace = SessionTrace(seed: seed, task: "\(arm.rawValue)_\(missing)")
    let history = FrameHistory()
    var layouts = [Layout]()
    let start = DispatchTime.now().uptimeNanoseconds
    var layoutStart: UInt64 = 0
    let original = controls(window) { layoutStart = DispatchTime.now().uptimeNanoseconds }
    for step in 0..<10 {
        let commandStart = step == 0 ? start : DispatchTime.now().uptimeNanoseconds
        trace.step = step
        trace.frame = step + 1
        let clear = missing == 100 || (missing == 50 && (Int(seed) + step / 2 + step % 2).isMultiple(of: 2))
        for control in original { control.button.setAccessibilityLabel(clear ? "" : control.label) }
        let command = window.instruction
        guard original.allSatisfy({ ($0.button.accessibilityLabel() ?? "") == (clear ? "" : $0.label) })
        else { throw ProbeFailure.accessibility }
        layouts.append(Layout(command: command, frames: original.map { $0.button.frame }))
        var fields: [String: Any] = ["clear": clear]
        fields["start_ns"] = commandStart
        if step == 0 { fields["layout_start_ns"] = layoutStart }
        let (route, outcome) = try await attempt(probe, round: step, command: command, arm: arm,
                                                templates: templates, trace: trace, options: options,
                                                rendered: { start, end in
            fields["render_start_ns"] = start
            fields["render_end_ns"] = end
        }, history: history)
        let end = DispatchTime.now().uptimeNanoseconds
        fields["route"] = route?.rawValue ?? "none"
        trace.emit(outcome.rawValue, fields, at: end)
        guard outcome == .verified, window.targetHits == step + 1 else { throw ProbeFailure.accessibility }
    }
    for i in layouts.indices where layouts[..<i].contains(where: { $0.frames == layouts[i].frames }) {
        throw ProbeFailure.staleFrame
    }
    trace.emit("batch", ["start_ns": start])
    return layouts
}

@MainActor
func runOffscreenRouting(parityOnly: Bool = false, vetoPair: Bool = false) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        do {
            let options = try SessionOptions([])
            let templates = try Templates()
            // A separate invocation keeps reference preparation out of every reported interval.
            if parityOnly {
                for seed in UInt64(42)...71 {
                    for missing in [50, 100] {
                        _ = try await batch(seed: seed, missing: missing, arm: .parity,
                                            templates: templates, options: options)
                    }
                }
                exit(0)
            }
            if vetoPair { try await checkVeto(templates, options: options) }
            else { try await checkRouting(templates, options: options) }
            let comparison: Arm = vetoPair ? .veto : .visual
            for seed in UInt64(42)...71 {
                var reference: [Layout]?
                for missing in vetoPair ? [50] : [0, 50, 100] {
                    for hybrid in [seed.isMultiple(of: 2), !seed.isMultiple(of: 2)] {
                        let layouts = try await batch(seed: seed, missing: missing, arm: hybrid ? .hybrid : comparison,
                                                       templates: templates, options: options)
                        if let reference, reference != layouts { throw ProbeFailure.staleFrame }
                        reference = layouts
                    }
                }
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Offscreen routing failed: \(captureDiagnostic(error))\n".utf8))
            exit(1)
        }
    }
    app.run()
    exit(1)
}
