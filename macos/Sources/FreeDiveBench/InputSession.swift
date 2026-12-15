import CoreGraphics
import Foundation
import FreeDiveMacCore

/// Local test driver. The real host must supply independent hardware evidence.
struct InputSession {
    enum Mode { case active, yielded, paused, cancelled }
    enum Signal { case takeover, wait, stop, escape, spokenYes }
    struct Context: Equatable {
        let window: Int
        let intent: Int
        let target: Scenario
        let revision: Int
    }
    private struct Request {
        let context: Context
        let armedAt: UInt64
        var held: Bool
        var releasedAt: UInt64?
    }

    static let tag: Int64 = 0x4644_5052_4F42_4538
    static let lifetimeNS: UInt64 = 10_000_000_000
    private(set) var mode = Mode.active
    private(set) var dragging = false
    private(set) var prompts = 0
    private var pending: Request?
    private var anchor: CGPoint?
    private var interrupted: Context?
    private var interruptedAt: UInt64 = 0
    var canDispatch: Bool { mode == .active && pending == nil }

    @discardableResult
    mutating func arm(_ context: Context, at time: UInt64, tabDown: Bool) -> Bool {
        guard canDispatch, !dragging else { return false }
        prompts += 1
        pending = Request(context: context, armedAt: time, held: tabDown)
        return true
    }

    mutating func invalidate() { pending = nil }

    mutating func tab(_ event: CGEvent, context: Context, focused: Bool,
                      verified: Bool, now: UInt64) -> Bool {
        guard let request = pending else { return false }
        guard focused, request.context == context, now >= request.armedAt,
              now - request.armedAt < Self.lifetimeNS else {
            invalidate()
            return false
        }
        if event.type == .keyUp && verified && event.timestamp > request.armedAt &&
            event.timestamp <= now && event.getIntegerValueField(.keyboardEventKeycode) == 48 &&
            !SyntheticEventTagging.isTagged(event, magicTag: Self.tag) {
            pending?.held = false
            pending?.releasedAt = event.timestamp
        }
        guard !request.held, event.timestamp > (request.releasedAt ?? request.armedAt), event.timestamp <= now,
              ApprovalInput.acceptsTab(event, panelFocused: focused, physicalOriginVerified: verified,
                                       armedAt: request.armedAt, syntheticTag: Self.tag) else { return false }
        invalidate()
        return true
    }

    mutating func startDrag(at point: CGPoint) {
        guard canDispatch else { return }
        anchor = point
        dragging = true
    }

    // Return true only when the caller owes a single mouse-up cleanup.
    mutating func interrupt(_ signal: Signal, context: Context) -> Bool {
        guard mode != .cancelled, signal != .spokenYes else { return false }
        switch signal {
        case .takeover:
            guard mode == .active else { return false }
            mode = .yielded
        case .wait: mode = .paused
        case .stop, .escape: mode = .cancelled
        case .spokenYes: return false
        }
        interrupted = context
        interruptedAt = DispatchTime.now().uptimeNanoseconds
        invalidate()
        anchor = nil
        defer { dragging = false }
        return dragging
    }

    mutating func motion(_ point: CGPoint, pointing: Bool, context: Context) -> Bool {
        guard mode == .active else { return false }
        guard let origin = anchor, !pointing || dragging else {
            anchor = point
            return false
        }
        guard hypot(point.x - origin.x, point.y - origin.y) > 18 else { return false }
        return interrupt(.takeover, context: context)
    }

    mutating func resume(observation: Context?, capturedAt: UInt64, explicit: Bool, reversible: Bool) {
        guard let observation, observation == interrupted, reversible, capturedAt > interruptedAt,
              capturedAt <= DispatchTime.now().uptimeNanoseconds,
              mode == .yielded || (mode == .paused && explicit) else { return }
        mode = .active
        interrupted = nil
    }
}
