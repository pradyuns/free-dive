import AppKit
import FreeDiveMacCore

/// Only host-resolved, display-safe values belong here. The demo uses fixtures.
enum ReviewEffect: CaseIterable {
    case email, message, payment, deletion

    var summary: (title: String, detail: String, action: String) {
        switch self {
        case .email: ("Send to Chandhan K.?", "chandhan@freedive.example · Field notes", "Send")
        case .message: ("Message Chandhan K.?", "Free Dive · “Meet at the trailhead?”", "Send")
        case .payment: ("Pay Trail Goods $54.20?", "1 daypack · Visa ending 4242 · Includes tax", "Pay")
        case .deletion: ("Delete Field notes.pdf?", "Documents · 1 file · Permanent", "Delete")
        }
    }
}

/// Key only while explicitly reviewing. Never use an NSButton action or a
/// default key equivalent as approval evidence.
@MainActor
final class ReviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private let approve = NSButton()
    private var pending: PendingApproval?
    private var heldTab = false
    private var heldMouse = false
    private var expiry: Task<Void, Never>?
    private var completion: ((ApprovalDecision) -> Void)?
    private let verify: (CGEvent) -> GestureOrigin
    private let currentRevision: () -> Int
    private let tag: Int64

    init?(effect: ReviewEffect, target: CGRect, visible: CGRect, tag: Int64,
          currentRevision: @escaping () -> Int, verify: @escaping (CGEvent) -> GestureOrigin = { _ in .unverified }) {
        let size = CGSize(width: 306, height: 116)
        guard let frame = ApprovalPlacement.frame(target: target, visible: visible, size: size) else { return nil }
        self.tag = tag
        self.verify = verify
        self.currentRevision = currentRevision
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        let card = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        card.material = .popover
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 16
        card.layer?.masksToBounds = true
        contentView = card
        let summary = effect.summary
        let title = NSTextField(labelWithString: summary.title)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.frame = NSRect(x: 14, y: 81, width: 278, height: 20)
        let detail = NSTextField(labelWithString: summary.detail)
        detail.font = .systemFont(ofSize: 12)
        detail.frame = NSRect(x: 14, y: 56, width: 278, height: 20)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelReview))
        cancel.frame = NSRect(x: 10, y: 10, width: 122, height: 36)
        approve.title = summary.action + "    Tab ⇥"
        approve.bezelStyle = .rounded
        approve.bezelColor = effect == .deletion ? .systemRed : .systemBlue
        approve.frame = NSRect(x: 134, y: 10, width: 162, height: 36)
        for view in [title, detail, cancel, approve] { card.addSubview(view) }
    }

    func present(completion: @escaping (ApprovalDecision) -> Void) {
        let revision = currentRevision()
        makeKeyAndOrderFront(nil)
        guard isKeyWindow else {
            orderOut(nil)
            completion(.cancelled)
            return
        }
        self.completion = completion
        heldTab = CGEventSource.keyState(.hidSystemState, key: 48)
        heldMouse = CGEventSource.buttonState(.hidSystemState, button: .left)
        let now = DispatchTime.now().uptimeNanoseconds
        pending = PendingApproval(revision: revision, armedAt: now, expires: now + 10_000_000_000)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.cancelReview()
        }
    }

    @objc func cancelReview() { finish(.cancelled) }

    private func finish(_ result: ApprovalDecision) {
        guard let callback = completion else { return }
        completion = nil
        pending = nil
        expiry?.cancel()
        orderOut(nil)
        callback(result)
    }

    override func resignKey() {
        super.resignKey()
        cancelReview()
    }

    override func sendEvent(_ event: NSEvent) {
        guard pending != nil else { return super.sendEvent(event) }
        if event.type == .keyDown && event.keyCode == 53 { return cancelReview() }
        if event.type == .keyUp && event.keyCode == 48 { heldTab = false; return }
        let mouse = [.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(event.type)
        guard mouse || event.type == .keyDown else { return super.sendEvent(event) }
        if !mouse && event.keyCode != 48 { return cancelReview() }
        let inside = mouse && approve.bounds.contains(approve.convert(event.locationInWindow, from: nil))
        let held = mouse ? heldMouse : heldTab
        if event.type == .leftMouseUp { heldMouse = false }
        guard let cg = event.cgEvent else { return cancelReview() }
        let result = pending?.receive(cg, now: DispatchTime.now().uptimeNanoseconds,
                                      revision: currentRevision(), focused: isKeyWindow && event.window === self,
                                      origin: verify(cg), held: held, inside: inside, tag: tag)
        if let result, result == .approved || result == .simulated { return finish(result) }
        if result == .cancelled { return cancelReview() }
        if mouse && !inside { super.sendEvent(event) }
    }
}
