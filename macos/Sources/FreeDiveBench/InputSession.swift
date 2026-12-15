import CoreGraphics
import Foundation
import FreeDiveMacCore

/// Local test driver. The real host must supply independent hardware evidence.
struct InputSession {
    enum Mode { case active, yielded, paused, cancelled }
    enum ArmResult: String { case armed, pending, yielded, paused, cancelled, dragging }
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
    static let quietNS: UInt64 = 300_000_000
    private static let motionWindowNS: UInt64 = 250_000_000
    private var anchorAt: UInt64 = 0
    private(set) var mode = Mode.active
    private(set) var dragging = false
    private(set) var prompts = 0
    private var pending: Request?
    private var anchor: CGPoint?
    private var interrupted: Context?
    private var interruptedAt: UInt64 = 0
    var canDispatch: Bool { mode == .active && pending == nil }

    @discardableResult
    mutating func arm(_ context: Context, at time: UInt64, tabDown: Bool) -> ArmResult {
        if let pending, time >= pending.armedAt, time - pending.armedAt >= Self.lifetimeNS {
            invalidate()
        }
        switch mode {
        case .yielded: return .yielded
        case .paused: return .paused
        case .cancelled: return .cancelled
        case .active: break
        }
        if dragging { return .dragging }
        if pending != nil { return .pending }
        prompts += 1
        pending = Request(context: context, armedAt: time, held: tabDown)
        return .armed
    }

    mutating func invalidate() { pending = nil }

    // One-shot fixture request for a per-action OS challenge. Only the
    // in-process stub may substitute a simulated response for authentication.
    mutating func resolveFixture(_ context: Context, accepted: Bool, now: UInt64) -> Bool {
        defer { invalidate() }
        guard let request = pending, mode == .active, accepted, context == request.context,
              now >= request.armedAt else { return false }
        return now - request.armedAt < Self.lifetimeNS
    }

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
    mutating func interrupt(_ signal: Signal, context: Context,
                            at time: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard mode != .cancelled, signal != .spokenYes else { return false }
        switch signal {
        case .takeover:
            if mode == .yielded {
                interruptedAt = max(interruptedAt, time)
                return false
            }
            guard mode == .active else { return false }
            mode = .yielded
        case .wait: mode = .paused
        case .stop, .escape: mode = .cancelled
        case .spokenYes: return false
        }
        interrupted = context
        interruptedAt = time
        invalidate()
        anchor = nil
        defer { dragging = false }
        return dragging
    }

    mutating func motion(_ point: CGPoint, pointing: Bool, context: Context,
                            at time: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        if mode == .yielded { return interrupt(.takeover, context: context, at: time) }
        guard mode == .active else { return false }
        let recent = time >= anchorAt && time - anchorAt < Self.motionWindowNS
        guard let origin = anchor, dragging || (!pointing && recent) else {
            anchorAt = time
            anchor = point
            return false
        }
        guard hypot(point.x - origin.x, point.y - origin.y) > 18 else { return false }
        return interrupt(.takeover, context: context, at: time)
    }

    mutating func resume(observation: Context?, capturedAt: UInt64, explicit: Bool,
                         reversible: Bool, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard let observation, observation == interrupted, reversible, capturedAt > interruptedAt,
              capturedAt <= now,
              (mode == .yielded && capturedAt - interruptedAt >= Self.quietNS) || (mode == .paused && explicit) else { return }
        mode = .active
        interrupted = nil
    }
}
