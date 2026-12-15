import CoreGraphics
import Foundation

// Package-local evidence for the Swift host. None of these values come from the model.
package struct DocumentPin: Equatable {
    package let pid: pid_t
    package let processLifetime: UInt64 // trusted host token, changes on PID reuse
    package let window: CGWindowID
    package var document: UInt64
    package init(pid: pid_t, processLifetime: UInt64, window: CGWindowID, document: UInt64) {
        self.pid = pid
        self.processLifetime = processLifetime
        self.window = window
        self.document = document
    }
}

package struct TargetScope: Equatable {
    package var root: DocumentPin
    package var attached: Set<CGWindowID>
    package var terminal: Bool?
    package init(root: DocumentPin, attached: Set<CGWindowID>, terminal: Bool?) {
        self.root = root
        self.attached = attached
        self.terminal = terminal
    }
}

package struct MacControl: Equatable {
    package let window: CGWindowID
    package var pid: pid_t
    package var identity: UInt64
    package var secure: Bool
    package init(window: CGWindowID, pid: pid_t, identity: UInt64, secure: Bool) {
        self.window = window
        self.pid = pid
        self.identity = identity
        self.secure = secure
    }
}

/// Opaque, host-issued change counters. No draft, account or recipient text.
package struct EffectVersions: Equatable {
    package var recipient, content, attachments, amount, account, selection: UInt64
    package init(recipient: UInt64, content: UInt64, attachments: UInt64,
                 amount: UInt64, account: UInt64, selection: UInt64) {
        self.recipient = recipient
        self.content = content
        self.attachments = attachments
        self.amount = amount
        self.account = account
        self.selection = selection
    }
}

package enum MacCommand: Equatable {
    case click(CGPoint), drag(CGPoint, CGPoint)
    case edit(UInt64) // immutable host payload ID
    case shortcut(CGKeyCode, UInt64) // exact key and modifier flags

    fileprivate var points: [CGPoint?] {
        switch self {
        case .click(let point): [point]
        case .drag(let start, let end): [start, end]
        case .edit, .shortcut: [nil] // focused control
        }
    }
}

package enum Commitment { case pay, send, delete }
package enum CommandBinding: Equatable {
    case unknown, review, edit, move, commit(Commitment, EffectVersions)
}
package enum ResolvedEffect: Equatable { case reversible, commit(Commitment) }

fileprivate struct Observation: Equatable {
    let command: MacCommand
    let scope: TargetScope
    let controls: [MacControl]
    let binding: CommandBinding
}

package struct TargetEvidence: Equatable {
    fileprivate let observation: Observation
    fileprivate let id = UUID()
    package let effect: ResolvedEffect
    package let revision: UInt64
    package var command: MacCommand { observation.command }
    package var targets: [MacControl] { observation.controls }
}

/// One serialized resolver per pinned document. The executor owns authorization.
/// The reader must use app-scoped AX with the supplied timeout and return nil
/// for uncertain focus, identity, security, ownership or attachment evidence.
package final class MacTargetResolver {
    private let root: DocumentPin
    private let clock: () -> TimeInterval
    private let inventory: () -> TargetScope?
    private let owner: (CGPoint?) -> pid_t?
    private let lookup: (CGPoint?, Float) -> MacControl?
    private let binding: (MacCommand, [MacControl]) -> CommandBinding
    private var pending: TargetEvidence?
    private var epoch: UInt64 = 0
    private var revision: UInt64 = 0

    package init(root: DocumentPin, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                 inventory: @escaping () -> TargetScope?, owner: @escaping (CGPoint?) -> pid_t?,
                 lookup: @escaping (CGPoint?, Float) -> MacControl?,
                 binding: @escaping (MacCommand, [MacControl]) -> CommandBinding) {
        self.root = root
        self.clock = clock
        self.inventory = inventory
        self.owner = owner
        self.lookup = lookup
        self.binding = binding
    }

    package func invalidate() {
        epoch += 1
        pending = nil
    }

    private func observe(_ command: MacCommand) -> Observation? {
        let deadline = clock() + SafeAXPolicy.proposedTotalWalkDeadlineSeconds
        guard root.pid > 0, root.pid != getpid(), root.processLifetime != 0,
              root.window != 0, root.document != 0,
              let scope = inventory(), scope.root == root, scope.terminal == false else { return nil }
        if case .edit(0) = command { return nil }
        var controls: [MacControl] = []
        for point in command.points {
            if let point, !point.x.isFinite || !point.y.isFinite { return nil }
            guard clock() < deadline, owner(point) == root.pid else { return nil }
            let start = clock()
            let timeout = min(SafeAXPolicy.proposedMessagingTimeoutSeconds, Float(deadline - start))
            guard timeout > 0, let control = lookup(point, timeout),
                  clock() - start <= Double(timeout), control.identity != 0, !control.secure,
                  control.pid == root.pid, control.window != 0,
                  control.window == root.window || scope.attached.contains(control.window) else { return nil }
            controls.append(control)
        }
        guard clock() < deadline else { return nil }
        let result = binding(command, controls)
        switch (command, result) {
        case (_, .unknown): return nil
        case (.drag, .move), (.edit, .edit), (.click, .review), (.shortcut, .review),
             (.shortcut, .edit), (.click, .commit), (.shortcut, .commit): break
        default: return nil
        }
        guard clock() < deadline, inventory() == scope, clock() < deadline else { return nil }
        return Observation(command: command, scope: scope, controls: controls, binding: result)
    }

    package func resolve(_ command: MacCommand) -> TargetEvidence? {
        let started = epoch
        guard let observation = observe(command), started == epoch else { invalidate(); return nil }
        if let pending, pending.observation == observation { return pending }
        invalidate()
        revision += 1
        let effect: ResolvedEffect
        if case let .commit(kind, _) = observation.binding { effect = .commit(kind) }
        else { effect = .reversible }
        let evidence = TargetEvidence(observation: observation, effect: effect, revision: revision)
        pending = evidence
        return evidence
    }

    /// Consume even on drift. This cannot grant approval or verify an effect.
    package func recheck(_ evidence: TargetEvidence) -> Bool {
        guard pending == evidence else { return false }
        defer { invalidate() }
        return observe(evidence.observation.command) == evidence.observation && pending == evidence
    }

    package enum DragResult {
        case notStarted
        case completed // simulated sequence only
        case uncertain // cleanup may click or drop, never retry automatically
    }

    /// Offline rehearsal only. No posting, waiting or global event monitors.
    package func simulateDrag(_ evidence: TargetEvidence, tag: Int64,
                              interrupted: () -> Bool, record: (CGEvent) -> Void) -> DragResult {
        guard case let .drag(start, end) = evidence.observation.command, tag != 0,
              recheck(evidence) else { return .notStarted }
        let started = epoch
        func current() -> Bool { !interrupted() && started == epoch }
        func targetsUnchanged() -> Bool {
            current() && observe(evidence.command) == evidence.observation && current()
        }
        func event(_ type: CGEventType, _ point: CGPoint) -> CGEvent? {
            guard let e = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else { return nil }
            SyntheticEventTagging.tag(e, magicTag: tag)
            return e
        }
        guard let up = event(.leftMouseUp, start), let down = event(.leftMouseDown, start), current() else { return .notStarted }
        record(down)
        // Keep cleanup distinct from an intended drop. This trace is never a
        // live cancellation strategy, even at a previously validated point.
        func cleanup() -> DragResult {
            record(up)
            return .uncertain
        }
        for index in 1...12 {
            guard targetsUnchanged() else { return cleanup() }
            let t = CGFloat(index) / 12
            let point = CGPoint(x: start.x * (1 - t) + end.x * t, y: start.y * (1 - t) + end.y * t)
            guard let move = event(.leftMouseDragged, point) else { return cleanup() }
            up.location = point
            record(move)
        }
        guard targetsUnchanged() else { return cleanup() }
        record(up)
        return current() ? .completed : .uncertain
    }
}
