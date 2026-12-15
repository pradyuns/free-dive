import Foundation
import CoreGraphics
import FreeDiveMacCore

func checkMacTargets() {
    let root = DocumentPin(pid: getpid() + 1, window: 11, document: 1)
    let start = CGPoint(x: -40, y: 30)
    let end = CGPoint(x: 80, y: 10)
    let click = MacCommand.click(start)
    let drag = MacCommand.drag(start, end)
    var scope = TargetScope(root: root, attached: [12], terminal: false)
    var control = MacControl(window: 11, pid: root.pid, identity: 40, secure: false)
    var destination = MacControl(window: 12, pid: root.pid, identity: 41, secure: false)
    var fields = EffectVersions(recipient: 1, content: 1, attachments: 1, amount: 1, account: 1, selection: 1)
    var binding: CommandBinding = .review
    var now = 0.0
    var delay = 0.0
    var bindingDelay = 0.0
    var reads = 0
    var owner = root.pid
    let resolver = MacTargetResolver(root: root, clock: { now }, inventory: { scope },
        owner: { _ in owner }, lookup: { point, timeout in
            precondition(timeout > 0 && timeout <= 0.0401)
            reads += 1
            now += delay
            return point == end ? destination : control
        }, binding: { command, targets in
            now += bindingDelay
            switch command {
            case .edit: return .edit
            case .shortcut(36, 0): return .commit(.send, fields)
            case .shortcut: return .unknown
            case .drag: return targets.map(\.identity) == [40, 41] ? .move : .unknown
            case .click: return binding
            }
        })

    precondition(resolver.resolve(click)?.effect == .reversible)
    precondition(resolver.resolve(.edit(1))?.effect == .reversible)
    precondition(resolver.resolve(.shortcut(36, 1)) == nil)
    let send = resolver.resolve(.shortcut(36, 0))!
    precondition(send.effect == .commit(.send))
    fields.recipient += 1
    precondition(!resolver.recheck(send))
    let review = resolver.resolve(click)!
    binding = .commit(.pay, fields)
    precondition(!resolver.recheck(review))
    precondition(resolver.resolve(click)?.effect == .commit(.pay))
    for key in [\EffectVersions.recipient, \.content, \.attachments, \.amount, \.account, \.selection] {
        let before = resolver.resolve(click)!
        fields[keyPath: key] += 1
        binding = .commit(.pay, fields)
        precondition(!resolver.recheck(before))
        precondition(resolver.resolve(click)!.revision != before.revision)
    }
    let original = resolver.resolve(click)!
    control.identity += 1 // replacement with the same label and function
    precondition(!resolver.recheck(original))
    control.identity -= 1
    precondition(!resolver.recheck(original))
    let fresh = resolver.resolve(click)!
    precondition(resolver.recheck(fresh) && !resolver.recheck(fresh))
    binding = .unknown
    precondition(resolver.resolve(click) == nil)
    owner = getpid()
    let priorReads = reads
    precondition(resolver.resolve(click) == nil && reads == priorReads)
    owner = root.pid
    control.secure = true
    precondition(resolver.resolve(.edit(1)) == nil)
    control.secure = false
    for terminal: Bool? in [true, nil] {
        scope.terminal = terminal
        precondition(resolver.resolve(.edit(1)) == nil)
    }
    scope.terminal = false
    scope.root.document += 1
    precondition(resolver.resolve(.edit(1)) == nil)
    scope.root = root
    let attached = resolver.resolve(drag)!
    scope.attached = []
    precondition(!resolver.recheck(attached))
    scope.attached = [12]
    destination.pid += 1
    precondition(resolver.resolve(drag) == nil)
    destination.pid -= 1
    delay = 0.05
    precondition(resolver.resolve(drag) == nil)
    delay = 0

    bindingDelay = 0.13
    precondition(resolver.resolve(drag) == nil)
    bindingDelay = 0
    precondition(resolver.resolve(.click(CGPoint(x: CGFloat.nan, y: 0))) == nil)
    let focused = resolver.resolve(.shortcut(36, 0))!
    control.identity += 1
    precondition(!resolver.recheck(focused))
    control.identity -= 1

    for finalMove in [false, true] {
        let attempt = resolver.resolve(drag)!
        var moves = 0
        var releases = 0
        var last = start
        let completed = resolver.simulateDrag(attempt, tag: 99, interrupted: { false }) { event in
            if event.type == .leftMouseDragged {
                moves += 1
                last = event.location
                if finalMove && last == end { destination.identity += 1 }
                if !finalMove && moves == 2 { resolver.invalidate() }
            }
            if event.type == .leftMouseUp {
                releases += 1
                precondition(event.location == last)
            }
        }
        precondition(!completed && releases == 1 && moves == (finalMove ? 12 : 2),
                     "Drag continued after invalidation or destination replacement")
        destination.identity = 41
    }
    for stop in [0, 1, 5, 99] {
        let evidence = resolver.resolve(drag)!
        var events: [CGEventType] = []
        let finished = resolver.simulateDrag(evidence, tag: 99, interrupted: { events.count >= stop }) { event in
            precondition(SyntheticEventTagging.isTagged(event, magicTag: 99))
            events.append(event.type)
        }
        precondition(finished == (stop == 99))
        if stop == 0 { precondition(events.isEmpty) }
        else {
            precondition(events.first == .leftMouseDown && events.last == .leftMouseUp)
            precondition(events.filter { $0 == .leftMouseUp }.count == 1)
            if stop < 99 { precondition(events.count == stop + 1) }
        }
    }
    print("Mac target, effect revision and simulated drag checks passed.")
}
