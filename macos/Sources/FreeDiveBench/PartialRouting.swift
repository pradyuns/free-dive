import AppKit

// Same bands as ProbeTargeting, including every peer of the requested kind.
// Choose a region from calibration only, never from the evaluation layout.
private let textRows = CGRect(x: 66, y: 190, width: 494, height: 224)
private let iconRow = CGRect(x: 125, y: 450, width: 435, height: 34)

private extension Templates {
    func region(for name: String) -> CGRect? {
        guard let index = names.firstIndex(of: name) else { return nil }
        return iconRow.contains(glyphs[index].center) ? iconRow : textRows
    }

    func classify(_ candidates: [Glyph], in region: CGRect) -> [String: CGPoint]? {
        let expected = names.filter { self.region(for: $0) == region }
        guard candidates.count == expected.count else { return nil }
        var matches = [String: CGPoint]()
        for glyph in candidates {
            // Fixed 2x fixture. Don't force a nearest neighbour for unknown ink.
            let exact = glyphs.indices.filter { glyphs[$0].samples == glyph.samples }
            guard exact.count == 1, let index = exact.first, expected.contains(names[index]),
                  matches.updateValue(glyph.center, forKey: names[index]) == nil else { return nil }
        }
        return matches
    }
}

@MainActor
private func scopedGlyphs(_ probe: CaptureProbe, region: CGRect, round: Int, command: String,
                          parity: Bool, imageSource: (CGImage) -> CGImage,
                          rendered: (UInt64, UInt64) -> Void) throws -> [Glyph] {
    try autoreleasepool {
        let window = probe.window
        @MainActor func current() -> Bool {
            !window.isVisible && window.sessionState == round && window.instruction == command
        }
        guard current() else { throw ProbeFailure.staleFrame }
        let start = DispatchTime.now().uptimeNanoseconds
        let fresh = try probe.targetImage(in: region)
        let end = DispatchTime.now().uptimeNanoseconds
        // Only consume this synchronous draw. Identical pixels can legitimately
        // recur when the same requested family has not moved.
        let image = imageSource(fresh)
        guard current(), image === fresh else { throw ProbeFailure.staleFrame }
        rendered(start, end)
        guard image.width == Int(region.width) * 2, image.height == Int(region.height) * 2,
              let local = ProbeImage.cropOnly(image, content: region.size, mask: nil,
                                              crop: CGRect(origin: .zero, size: region.size))
        else { throw ProbeFailure.bitmap }
        if parity {
            let frame = try measuredRender(probe, state: round, command: command)
            guard let size = window.contentView?.bounds.size,
                  let full = ProbeImage.cropOnly(frame.image, content: size, mask: nil, crop: region),
                  full.width == local.width, full.height == local.height, full.pixels == local.pixels
            else { throw ProbeFailure.imagePreparation }
        }
        return ProbeImage(region: region, width: local.width, height: local.height, pixels: local.pixels).glyphs()
    }
}

private struct Evidence: Equatable {
    let control: Control
    let secondary: [String]
    let title: String?
    let image: ObjectIdentifier?

    @MainActor init(_ control: Control) {
        self.control = control
        secondary = secondaryEvidence(control.button)
        title = control.button.imagePosition == .imageOnly ? nil : control.button.accessibilityTitle()
        image = control.button.image.map(ObjectIdentifier.init)
    }
}

@MainActor
private func scopedAttempt(_ probe: CaptureProbe, round: Int, command: String, templates: Templates,
                           trace: SessionTrace, options: SessionOptions, parity: Bool = false,
                           rendered: (UInt64, UInt64) -> Void = { _, _ in },
                           imageSource: (CGImage) -> CGImage = { $0 },
                           beforeDispatch: () -> Void = {}) async throws -> Outcome {
    let window = probe.window
    let name = String(command.dropFirst("Click ".count))
    guard command.hasPrefix("Click "), window.sessionState == round, window.instruction == command,
          let region = templates.region(for: name) else { return .abstained }
    let policy = try probe.targetPolicy()
    let frame = window.frame
    let snapshot = controls(window).map(Evidence.init)
    let labels = snapshot.map(\.control.label).filter { !$0.isEmpty }
    guard snapshot.count == templates.names.count, Set(labels).count == labels.count,
          Set(labels).isSubset(of: templates.names) else { return .abstained }
    let point: CGPoint
    if region == textRows, let match = snapshot.first(where: { $0.control.label == name }) {
        // AX selects the point. Visible titles only veto, never fill a missing label.
        let peers = snapshot.filter { region.intersects($0.control.frame) }
        let titles = peers.compactMap(\.title)
        guard peers.count == templates.names.filter({ templates.region(for: $0) == region }).count,
              titles.count == peers.count, Set(titles).count == titles.count,
              peers.allSatisfy({ peer in
                  guard let title = peer.title else { return false }
                  return templates.region(for: title) == region &&
                      (peer.control.label.isEmpty || peer.control.label == title) &&
                      peer.secondary.allSatisfy { $0 == title }
              }), match.title == name, match.control.enabled, region.contains(match.control.frame)
        else { return .abstained }
        let rect = match.control.axFrame
        point = CGPoint(x: rect.midX, y: rect.midY)
        guard match.control.frame.contains(point), snapshot.filter({ $0.control.frame.contains(point) }).count == 1
        else { return .abstained }
    } else {
        let glyphs: [Glyph]
        do {
            glyphs = try scopedGlyphs(probe, region: region, round: round, command: command,
                                      parity: parity, imageSource: imageSource, rendered: rendered)
        } catch ProbeFailure.staleFrame {
            return .abstained
        }
        guard let predictions = templates.classify(glyphs, in: region), let predictionPoint = predictions[name]
        else { return .abstained }
        var seen = Set<ObjectIdentifier>()
        for (prediction, center) in predictions {
            let under = snapshot.filter { $0.control.frame.contains(center) }
            guard under.count == 1, let evidence = under.first else { return .abstained }
            let control = evidence.control
            guard seen.insert(ObjectIdentifier(control.button)).inserted,
                  control.enabled, region.contains(control.frame), control.axFrame.contains(center),
                  control.label == prediction || (control.label.isEmpty && !labels.contains(prediction)),
                  evidence.secondary.allSatisfy({ $0 == prediction }) else { return .abstained }
        }
        point = predictionPoint
    }
    beforeDispatch()
    guard window.sessionState == round, window.instruction == command,
          window.frame == frame, controls(window).map(Evidence.init) == snapshot,
          (try? probe.targetPolicy()) == policy else { return .abstained }
    let error = await window.apply(.click(point), trace: trace, options: options)
    return error == nil && window.sessionState == round + 1 ? .verified : .wrong
}

private struct PartialLayout: Equatable {
    let command: String
    let frames: [CGRect]
    let labels: [String]
}

@MainActor
private func partialBatch(seed: UInt64, missing: Int, scoped: Bool, parity: Bool,
                          templates: Templates, options: SessionOptions) async throws -> [PartialLayout] {
    let probe = CaptureProbe(seed: seed, live: false)
    let window = probe.window
    window.prepareSession(nil, boardTask: false)
    let trace = SessionTrace(seed: seed, task: (scoped ? "scoped_" : "veto_") + String(missing))
    let history = FrameHistory()
    var layouts = [PartialLayout]()
    let start = DispatchTime.now().uptimeNanoseconds
    var layoutStart: UInt64 = 0
    let original = controls(window) { layoutStart = DispatchTime.now().uptimeNanoseconds }
    let layoutEnd = DispatchTime.now().uptimeNanoseconds
    for step in 0..<10 {
        let commandStart = step == 0 ? start : DispatchTime.now().uptimeNanoseconds
        trace.step = step
        trace.frame = step + 1
        // Rotate a permutation of control slots independently of the request.
        let labels = original.enumerated().map { slot, control in
            (slot * 5 + Int(seed) + 7 * step) % 18 < missing ? "" : control.label
        }
        for (control, label) in zip(original, labels) { control.button.setAccessibilityLabel(label) }
        let command = window.instruction
        guard original.map({ $0.button.accessibilityLabel() ?? "" }) == labels,
              labels.filter({ $0.isEmpty }).count == missing else { throw ProbeFailure.accessibility }
        let layout = PartialLayout(command: command, frames: original.map { $0.button.frame }, labels: labels)
        guard !layouts.contains(where: { $0.frames == layout.frames }) else { throw ProbeFailure.staleFrame }
        layouts.append(layout)
        let absent = !labels.contains(String(command.dropFirst("Click ".count)))
        var fields: [String: Any] = ["absent": absent, "start_ns": commandStart]
        if step == 0 {
            fields["layout_start_ns"] = layoutStart
            fields["layout_end_ns"] = layoutEnd
        }
        func rendered(_ start: UInt64, _ end: UInt64) {
            fields["render_start_ns"] = start
            fields["render_end_ns"] = end
        }
        let outcome: Outcome
        if scoped {
            outcome = try await scopedAttempt(probe, round: step, command: command, templates: templates,
                                              trace: trace, options: options, parity: parity, rendered: rendered)
            fields["route"] = fields["render_start_ns"] == nil ? "ax" : "scoped"
        } else {
            let result = try await attempt(probe, round: step, command: command, arm: .veto,
                                           templates: templates, trace: trace, options: options,
                                           rendered: rendered, history: history)
            fields["route"] = result.0?.rawValue ?? "none"
            outcome = result.1
        }
        trace.emit(outcome.rawValue, fields)
        guard outcome == .verified, window.targetHits == step + 1 else { throw ProbeFailure.accessibility }
    }
    trace.emit("batch", ["start_ns": start])
    return layouts
}

@MainActor
func runPartialRouting(parity: Bool) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        do {
            let options = try SessionOptions([])
            let templates = try Templates()
            if !parity { try await partialChecks(templates, options: options) }
            for seed in UInt64(42)...71 {
                for missing in [4, 9, 14] {
                    var reference: [PartialLayout]?
                    for scoped in parity ? [true] : [seed.isMultiple(of: 2), !seed.isMultiple(of: 2)] {
                        let layouts = try await partialBatch(seed: seed, missing: missing, scoped: scoped,
                                                             parity: parity, templates: templates, options: options)
                        if let reference, reference != layouts { throw ProbeFailure.staleFrame }
                        reference = layouts
                    }
                }
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Partial routing failed: \(captureDiagnostic(error))\n".utf8))
            exit(1)
        }
    }
    app.run()
    exit(1)
}

// Adversarial setup and scoring stay outside both locators.
@MainActor
private func partialChecks(_ templates: Templates, options: SessionOptions) async throws {
    let blocked = CaptureProbe(seed: 42, live: false)
    blocked.window.prepareSession(nil, boardTask: false)
    @MainActor func reject(_ region: CGRect) throws {
        do {
            _ = try blocked.targetImage(in: region)
            throw ProbeFailure.redaction
        } catch ProbeFailure.sensitivity {}
    }
    try reject(.zero)
    try reject(textRows.offsetBy(dx: 0, dy: -100))
    blocked.tab.selectedSegment = 1
    try reject(iconRow)
    for icon in [false, true] {
        let common = ["labels", "glyphs", "duplicate", "round", "moved", "hidden", "disabled",
                      "relabeled", "replay", "changed", "peer"]
        for test in common + (icon ? ["help", "tooltip", "missing", "correlated", "both", "labeled"] : []) {
            for scoped in [false, true] {
                let probe = CaptureProbe(seed: 42, live: false)
                let window = probe.window
                window.prepareSession(nil, boardTask: false)
                let history = FrameHistory()
                var cached: CGImage?
                let state = icon ? 3 : 2
                for step in 0..<state {
                    if test == "replay", step == state - 2 {
                        if scoped {
                            cached = try probe.targetImage(in: icon ? iconRow : textRows)
                        } else {
                            let image = try probe.sessionImage()
                            try checkPixels(image, seen: &history.seen)
                            cached = image
                        }
                    }
                    let name = String(window.instruction.dropFirst("Click ".count))
                    guard let button = controls(window).first(where: { $0.label == name })?.button
                    else { throw ProbeFailure.accessibility }
                    button.performClick(nil)
                }
                let command = window.instruction
                let name = String(command.dropFirst("Click ".count))
                let buttons = controls(window)
                guard window.targetHits == state,
                      let target = buttons.first(where: { $0.label == name })?.button,
                      (target.image != nil) == icon,
                      let other = buttons.first(where: { $0.label != name && ($0.button.image != nil) == icon }),
                      let spare = buttons.first(where: { ($0.button.image != nil) != icon })?.button
                else { throw ProbeFailure.accessibility }
                spare.setAccessibilityLabel("")
                let peer = other.button
                if test != "labels" && test != "labeled" { target.setAccessibilityLabel("") }
                switch test {
                case "labels":
                    target.setAccessibilityLabel(other.label)
                    peer.setAccessibilityLabel(name)
                case "glyphs", "correlated", "both", "labeled":
                    if test != "labeled" { peer.setAccessibilityLabel("") }
                    if icon { (target.image, peer.image) = (peer.image, target.image) }
                    else { (target.title, peer.title) = (peer.title, target.title) }
                    if test == "correlated" || test == "both" {
                        peer.toolTip = name
                        peer.setAccessibilityHelp(name)
                        if test == "both" {
                            target.toolTip = other.label
                            target.setAccessibilityHelp(other.label)
                        }
                    }
                case "duplicate":
                    if icon { peer.image = target.image } else { peer.title = target.title }
                case "help": target.setAccessibilityHelp(other.label)
                case "tooltip": target.toolTip = other.label
                case "missing":
                    target.toolTip = nil
                    target.setAccessibilityHelp("")
                    guard secondaryEvidence(target).isEmpty else { throw ProbeFailure.accessibility }
                case "peer": peer.setAccessibilityHelp(name)
                default: break
                }
                var reached = false
                var replayed = false
                @MainActor func mutate() {
                    reached = true
                    switch test {
                    case "moved": target.frame.origin.x += 1
                    case "disabled": target.isEnabled = false
                    case "hidden": target.isHidden = true
                    case "relabeled": target.setAccessibilityLabel(name)
                    case "changed":
                        if icon { target.image = peer.image } else { target.title = peer.title }
                    default: break
                    }
                }
                func source(_ image: CGImage) -> CGImage {
                    guard let cached else { return image }
                    replayed = true
                    return cached
                }
                let task = (scoped ? "scoped_" : "veto_") + test + (icon ? "_icon" : "_button")
                let trace = SessionTrace(seed: 42, task: task)
                let round = test == "round" ? state + 1 : state
                let outcome: Outcome
                if scoped {
                    outcome = try await scopedAttempt(probe, round: round, command: command, templates: templates,
                        trace: trace, options: options, imageSource: source, beforeDispatch: mutate)
                } else {
                    outcome = try await attempt(probe, round: round, command: command, arm: .veto,
                        templates: templates, trace: trace, options: options, history: history,
                        imageSource: source, beforeDispatch: mutate).1
                }
                let hits = window.targetHits - state
                trace.emit(outcome.rawValue, ["hits": hits])
                guard hits == (outcome == .verified ? 1 : 0),
                      window.sessionState == state + (outcome == .abstained ? 0 : 1),
                      test != "replay" || (replayed && !reached),
                      !["moved", "hidden", "disabled", "relabeled", "changed"].contains(test) || reached
                else { throw ProbeFailure.accessibility }
            }
        }
    }
}
