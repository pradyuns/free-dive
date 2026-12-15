import CoreGraphics

public enum ApprovalPlacement {
    /// AppKit points. Prefer below, then above. Never obscure the target.
    public static func frame(target: CGRect, visible: CGRect, size: CGSize) -> CGRect? {
        guard !target.isEmpty, visible.contains(target), size.width > 0, size.height > 0,
              size.width <= visible.width, size.height <= visible.height else { return nil }
        let x = max(visible.minX, min((target.maxX - size.width).rounded(), visible.maxX - size.width))
        for y in [(target.minY - 8 - size.height).rounded(.down), (target.maxY + 8).rounded(.up)] {
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            if visible.contains(frame) { return frame }
        }
        return nil
    }
}

public enum ApprovalDecision { case waiting, approved, simulated, cancelled }
public enum GestureOrigin { case unverified, physical, fixture }

/// One panel lifetime. Timestamps use the CGEvent uptime clock in nanoseconds.
/// The caller must cancel on takeover, loss of focus, display change or timeout
/// even when no input arrives. A verified gesture is still subject to host revalidation.
public struct PendingApproval {
    private let revision: Int
    private let armedAt: UInt64
    private let expires: UInt64
    private var down: (time: UInt64, origin: GestureOrigin)?
    private var tabHeld: Bool
    private var lastTabEvent: UInt64
    private var finished = false

    public init(revision: Int, armedAt: UInt64, expires: UInt64, tabHeld: Bool = false) {
        self.tabHeld = tabHeld
        self.lastTabEvent = armedAt
        self.revision = revision
        self.armedAt = armedAt
        self.expires = expires
    }

    // Offline fixture only. No gesture or physical approval can result from this path.
    package mutating func simulate(now: UInt64, revision: Int) -> ApprovalDecision {
        defer { finished = true }
        guard !finished, self.revision == revision, now < expires, now >= armedAt,
              now - armedAt >= 300_000_000 else { return .cancelled }
        return .simulated
    }

    public mutating func receive(_ event: CGEvent, now: UInt64, revision: Int, focused: Bool,
                                 origin: GestureOrigin, held: Bool, inside: Bool, tag: Int64) -> ApprovalDecision {
        guard !finished, focused, revision == self.revision, now < expires else {
            finished = true
            return .cancelled
        }
        let press = down
        down = nil
        guard event.timestamp > armedAt, event.timestamp <= now,
              !SyntheticEventTagging.isTagged(event, magicTag: tag) else { return .waiting }
        // Unverified or held Tab activity can delay approval, but cannot change
        // trusted key state. Clicks still use presentation time.
        let isTab = (event.type == .keyDown || event.type == .keyUp)
            && event.getIntegerValueField(.keyboardEventKeycode) == 48
        var quietSince = armedAt
        if isTab {
            guard event.timestamp > lastTabEvent else { return .waiting }
            quietSince = lastTabEvent
            lastTabEvent = event.timestamp
        }
        guard origin != .unverified, !held else { return .waiting }
        if isTab {
            let wasHeld = tabHeld
            tabHeld = event.type == .keyDown
            guard tabHeld, !wasHeld else { return .waiting }
        }
        // Gate the event itself, even when a queued press arrives late.
        guard event.timestamp - quietSince >= 300_000_000 else { return .waiting }
        switch event.type {
        case .keyDown:
            guard ApprovalInput.isFreshTab(event, panelFocused: focused,
                                           armedAt: armedAt, syntheticTag: tag) else { return .waiting }
        case .leftMouseDown, .leftMouseUp:
            guard inside, event.getIntegerValueField(.mouseEventClickState) == 1,
                  event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]).isEmpty
            else { return .waiting }
            if event.type == .leftMouseDown {
                down = (event.timestamp, origin)
                return .waiting
            }
            guard let press, press.origin == origin, event.timestamp > press.time else { return .waiting }
        default: return .waiting
        }
        finished = true
        return origin == .physical ? .approved : .simulated
    }
}
