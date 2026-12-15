import AppKit
import QuartzCore
import FreeDiveMacCore

// A listen-only tap and all generated events are scoped to this process.
// Never escalate to session-wide injection if the local route is unavailable.
@MainActor
final class LocalInputTap {
    private let context: InputSession.Context
    private var session = InputSession()
    private var seen = [CGEventType]()
    private var fault = false
    private var stopLatency: UInt64?
    private var releases = 0
    private var trigger: CGEventType?
    private let marker = InputSession.tag ^ 0x1111
    private let point: CGPoint
    private let window: BenchmarkWindow
    private var manual = false

    init(window: BenchmarkWindow) {
        self.window = window
        context = InputSession.Context(window: window.windowNumber, intent: 1, target: .mail, revision: 1)
        let p = window.convertPoint(toScreen: CGPoint(x: 650, y: 225))
        point = MacCoordinateTransform.livePrimaryDisplay().topLeftPoint(fromAppKit: p)
    }

    private func post(_ type: CGEventType, offset: CGFloat = 0, signal: Bool = false) {
        let event: CGEvent?
        switch type {
        case .keyDown, .keyUp:
            event = CGEvent(keyboardEventSource: nil, virtualKey: signal ? 53 : 48, keyDown: type == .keyDown)
        case .scrollWheel:
            event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)
        default:
            event = CGEvent(mouseEventSource: nil, mouseType: type,
                mouseCursorPosition: CGPoint(x: point.x + offset, y: point.y), mouseButton: .left)
        }
        guard let event else { fault = true; return }
        event.flags = []
        SyntheticEventTagging.tag(event, magicTag: signal ? marker : InputSession.tag)
        event.postToPid(getpid())
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        let received = DispatchTime.now().uptimeNanoseconds
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            fault = true
            return
        }
        if SyntheticEventTagging.isTagged(event, magicTag: InputSession.tag) {
            seen.append(type)
            return
        }
        let scripted = SyntheticEventTagging.isTagged(event, magicTag: marker)
        guard scripted != manual, session.dragging || session.mode == .yielded else { return }
        if session.mode == .yielded && (type == .keyUp || type == .leftMouseUp) {
            _ = session.interrupt(.takeover, context: context)
            return
        }
        // Unknown input can stop the fixture, but it can never authorize an action.
        let cleanup: Bool
        switch type {
        case .keyDown:
            let escape = event.getIntegerValueField(.keyboardEventKeycode) == 53
            cleanup = session.interrupt(escape ? .escape : .takeover, context: context)
        case .mouseMoved, .leftMouseDragged:
            cleanup = session.motion(event.location, pointing: false, context: context)
        case .leftMouseDown, .scrollWheel:
            cleanup = session.interrupt(.takeover, context: context)
        default: return
        }
        if cleanup {
            trigger = type
            post(.leftMouseUp)
            stopLatency = DispatchTime.now().uptimeNanoseconds - received
            releases += 1
        }
    }

    private func pump(_ seconds: Double) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !fault && Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, deadline.timeIntervalSinceNow, false)
        }
    }

    func run(manual: Bool) -> Bool {
        self.manual = manual
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                                    .scrollWheel, .keyDown, .keyUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard CGPreflightListenEventAccess(), CGPreflightPostEventAccess(),
              let tap = CGEvent.tapCreateForPid(pid: getpid(), place: .headInsertEventTap,
                options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, info in
                    if let info {
                        MainActor.assumeIsolated {
                            Unmanaged<LocalInputTap>.fromOpaque(info).takeUnretainedValue().receive(type, event)
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        defer {
            CFMachPortInvalidate(tap)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        for type in types { post(type) }
        pump(0.15)
        let observed = types.map { seen.contains($0) }
        guard !fault, observed.allSatisfy({ $0 }) else {
            print("Tag propagation failed in move/down/drag/up/scroll/keyDown/keyUp order:", observed)
            return false
        }
        print("Tagged move/down/drag/up/scroll/keyDown/keyUp observed by own-process tap")
        let cue = NSTextField(wrappingLabelWithString: "")
        func show(_ message: String) {
            cue.stringValue = message
            window.display()
            CATransaction.flush()
        }
        if manual {
            window.title = "Free Dive · Synthetic drag test"
            window.acceptsMouseMovedEvents = true
            let panel = NSView(frame: window.contentView!.bounds)
            window.contentView = panel
            cue.frame = CGRect(x: 40, y: 150, width: panel.bounds.width - 80, height: 210)
            cue.alignment = .center
            cue.font = .systemFont(ofSize: 30, weight: .semibold)
            panel.addSubview(cue)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            show("Get ready · Two short tests\nWait for the next prompt")
            pump(1.5)
        }
        for signal in [CGEventType.mouseMoved, .keyDown] {
            if manual {
                if signal == .keyDown {
                    show("Mouse detected · Hold the pointer still")
                    pump(2)
                }
                show(signal == .mouseMoved ? "1 of 2 · Move the mouse inside this window" : "2 of 2 · Press Escape now")
            }
            session = InputSession()
            releases = 0
            stopLatency = nil
            trigger = nil
            seen.removeAll()
            session.startDrag(at: manual ? CGEvent(source: nil)!.location : point)
            post(.leftMouseDown)
            for index in 0..<(manual ? 2000 : 10) {
                if fault || !session.canDispatch { break }
                post(.leftMouseDragged, offset: CGFloat(index % 20))
                if !manual && index == 2 {
                    post(signal, offset: 40, signal: true)
                    if signal == .keyDown { post(.keyUp, signal: true) }
                }
                pump(0.01)
            }
            if session.dragging { post(.leftMouseUp); return false }
            pump(0.05)
            guard !fault, releases == 1, seen.last == .leftMouseUp,
                  seen.filter({ $0 == .leftMouseUp }).count == 1,
                  seen.contains(.leftMouseDragged), let latency = stopLatency,
                  trigger == signal, (session.mode == .cancelled) == (signal == .keyDown) else { return false }
            let kind = session.mode == .cancelled ? "escape" : "takeover"
            print(manual ? "operator (origin unverified)" : "scripted", kind, "receiptToLastPostNS", latency)
        }
        if manual { show("Both tests complete · Thank you"); pump(0.7) }
        return true
    }
}
