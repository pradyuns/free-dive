import Foundation
import CoreGraphics
import FreeDiveMacCore

func checkMacTargets() {
    let root = DocumentPin(pid: getpid() + 1, processLifetime: 1, window: 11, document: 1)
    let start = CGPoint(x: -40, y: 30)
    let end = CGPoint(x: 80, y: 10)
    let click = MacCommand.click(start)
    let drag = MacCommand.drag(start, end)
    var scope = TargetScope(root: root, attached: [12], terminal: false)
    var control = MacControl(window: 11, pid: root.pid, identity: 40, secure: false)
    var destination = MacControl(window: 12, pid: root.pid, identity: 41, secure: false)
    var fields = EffectVersions(recipient: 1, content: 1, attachments: 1, amount: 1, account: 1, selection: 1)
    checkResolverGuards(root, start, end, fields)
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
    let focused = resolver.resolve(.shortcut(36, 0))!
    control.identity += 1
    precondition(!resolver.recheck(focused))
    control.identity -= 1

    let zeroTagAttempt = resolver.resolve(drag)!
    let zeroTagResult = resolver.simulateDrag(zeroTagAttempt, tag: 0, interrupted: { false }) { _ in
        preconditionFailure("Drag with a zero synthetic input tag emitted an event")
    }
    precondition(zeroTagResult == .notStarted, "Drag with a zero synthetic input tag must be refused")

    enum Drift { case invalidation, inventory, source, destination, finalDestination }
    for drift in [Drift.invalidation, .inventory, .destination, .source, .finalDestination] {
        let attempt = resolver.resolve(drag)!
        var moves = 0
        var releases: [CGPoint] = []
        var lastPoint = start
        let result = resolver.simulateDrag(attempt, tag: 99, interrupted: { false }) { event in
            if event.type == .leftMouseDragged {
                moves += 1
                lastPoint = event.location
                switch drift {
                case .invalidation where moves == 2: resolver.invalidate()
                case .inventory where moves == 2: scope.attached.insert(13)
                case .source where moves == 3: control.identity += 1
                case .destination where moves == 3: destination.identity += 1
                case .finalDestination where moves == 12: destination.identity += 1
                default: break
                }
            }
            if event.type == .leftMouseUp {
                releases.append(event.location)
            }
        }
        let expectedMoves = switch drift {
        case .invalidation, .inventory: 2
        case .source, .destination: 3
        case .finalDestination: 12
        }
        precondition(result == .uncertain && releases == [lastPoint] && moves == expectedMoves,
                     "\(drift) drift: \(moves) moves, releases \(releases)")
        control.identity = 40
        scope.attached = [12]
        destination.identity = 41
        precondition(resolver.simulateDrag(attempt, tag: 99, interrupted: { false }) { _ in
            preconditionFailure("Replayed drag after drift")
        } == .notStarted)
    }
    for stop in [0, 1, 5, 13, 14, 99] {
        let evidence = resolver.resolve(drag)!
        var events: [CGEventType] = []
        var lastPoint = start
        let finished = resolver.simulateDrag(evidence, tag: 99, interrupted: { events.count >= stop }) { event in
            precondition(SyntheticEventTagging.isTagged(event, magicTag: 99))
            if event.type == .leftMouseUp { precondition(event.location == lastPoint) }
            else { lastPoint = event.location }
            events.append(event.type)
        }
        precondition(finished == (stop == 0 ? .notStarted : stop == 99 ? .completed : .uncertain))
        precondition(resolver.simulateDrag(evidence, tag: 99, interrupted: { false }) { _ in
            preconditionFailure("Consumed drag replayed")
        } == .notStarted)
        if stop == 0 { precondition(events.isEmpty) }
        else {
            precondition(events.first == .leftMouseDown && events.last == .leftMouseUp)
            precondition(events.filter { $0 == .leftMouseUp }.count == 1)
            precondition(events.count == min(stop + 1, 14))
        }
    }
    print("Mac target, effect revision and simulated drag checks passed.")
}

private func checkResolverGuards(_ root: DocumentPin, _ start: CGPoint, _ end: CGPoint,
                                 _ fields: EffectVersions) {
    let click = MacCommand.click(start)
    let drag = MacCommand.drag(start, end)
    var scope = TargetScope(root: root, attached: [12], terminal: false)
    var window = root.window
    var identity: UInt64 = 40
    var binding = CommandBinding.review
    var onLookup: () -> Void = {}
    var now = 0.0
    var inventoryDelay = 0.0
    var ownerDelay = 0.0
    var ownerCalls = 0
    func makeResolver(_ pin: DocumentPin) -> MacTargetResolver {
        MacTargetResolver(root: pin, clock: { now }, inventory: {
            now += inventoryDelay
            return scope
        }, owner: { _ in
            ownerCalls += 1
            now += ownerDelay
            return pin.pid
        }, lookup: { _, _ in
            onLookup()
            return MacControl(window: window, pid: pin.pid, identity: identity, secure: false)
        }, binding: { _, _ in binding })
    }
    let resolver = makeResolver(root)
    let cached = resolver.resolve(click)!
    precondition(cached.command == click && resolver.resolve(click) == cached)
    for value in [CGFloat.nan, .infinity, -.infinity] {
        precondition(resolver.resolve(.click(CGPoint(x: value, y: 0))) == nil)
        precondition(resolver.resolve(.click(CGPoint(x: 0, y: value))) == nil)
    }
    window = 13
    precondition(resolver.resolve(click) == nil)
    window = 0
    scope.attached.insert(0) // membership alone would pass
    precondition(resolver.resolve(click) == nil)
    scope.attached.remove(0)
    window = root.window
    identity = 0
    precondition(resolver.resolve(click) == nil)
    identity = 40
    for pin in [DocumentPin(pid: getpid(), processLifetime: 1, window: window, document: 1),
                DocumentPin(pid: 0, processLifetime: 1, window: window, document: 1),
                DocumentPin(pid: -1, processLifetime: 1, window: window, document: 1),
                DocumentPin(pid: root.pid, processLifetime: 1, window: window, document: 0),
                DocumentPin(pid: root.pid, processLifetime: 0, window: window, document: 1)] {
        scope.root = pin
        precondition(makeResolver(pin).resolve(click) == nil)
    }
    scope.root = DocumentPin(pid: root.pid, processLifetime: 2, window: window, document: 1)
    precondition(resolver.resolve(click) == nil)
    scope.root = root

    let commit = CommandBinding.commit(.send, fields)
    let cases: [(MacCommand, [CommandBinding])] = [
        (click, [.review, commit]), (drag, [.move]), (.edit(1), [.edit]),
        (.shortcut(36, 0), [.review, .edit, commit])
    ]
    for (command, allowed) in cases {
        for candidate in [CommandBinding.unknown, .review, .edit, .move, commit] {
            binding = candidate
            precondition((resolver.resolve(command) != nil) == allowed.contains(candidate))
        }
    }
    binding = .edit
    precondition(resolver.resolve(.edit(0)) == nil)

    binding = .review
    onLookup = { scope.attached.insert(13) }
    precondition(resolver.resolve(click) == nil)
    scope.attached.remove(13)
    onLookup = { resolver.invalidate() }
    precondition(resolver.resolve(click) == nil)
    onLookup = {}
    let pending = resolver.resolve(click)!
    onLookup = { resolver.invalidate() }
    precondition(!resolver.recheck(pending))
    onLookup = {}

    // Exhaust the budget at each boundary, including the final inventory read.
    let expired = 0.2
    ownerCalls = 0
    inventoryDelay = expired
    precondition(resolver.resolve(click) == nil && ownerCalls == 0)
    inventoryDelay = 0
    ownerDelay = expired
    onLookup = { preconditionFailure("Lookup started after the deadline") }
    precondition(resolver.resolve(click) == nil)
    ownerDelay = 0
    onLookup = {}
    let valid = resolver.resolve(click)!
    onLookup = { inventoryDelay = expired }
    precondition(!resolver.recheck(valid))
    inventoryDelay = 0
    precondition(resolver.resolve(click) == nil)
    inventoryDelay = 0
    onLookup = {}

    // Interrupt inside target verification after five successful moves.
    binding = .move
    let attempt = resolver.resolve(drag)!
    var interrupted = false
    var moves = 0
    var releases: [CGPoint] = []
    var last = start
    let result = resolver.simulateDrag(attempt, tag: 7, interrupted: { interrupted }) { event in
        if event.type == .leftMouseDragged {
            moves += 1
            last = event.location
            if moves == 5 { onLookup = { interrupted = true } }
        }
        if event.type == .leftMouseUp { releases.append(event.location) }
    }
    precondition(interrupted && result == .uncertain && moves == 5 && releases == [last])
}
