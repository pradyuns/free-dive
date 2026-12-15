import AppKit
import FreeDiveMacCore

/// Only host-resolved, display-safe values belong here. The demo uses fixtures.
enum ReviewEffect: CaseIterable {
    case email, message, payment, deletion

    var summary: (title: String, detail: String, action: String) {
        switch self {
        case .email: ("Send to Chandhan K.?", "chandhan@freedive.example", "Send")
        case .message: ("Send to Chandhan K.?", "Free Dive workspace · Direct message", "Send")
        case .payment: ("Pay Trail Goods $54.20?", "Example order · Visa ending 4242", "Pay")
        case .deletion: ("Delete Field notes.pdf?", "Documents · Can’t be undone", "Delete")
        }
    }
}

/// A single hit target. The keycap is a shortcut hint, not a second button.
private final class CommitButton: NSButton {
    var destructive = false

    override func draw(_ dirtyRect: NSRect) {
        let color = destructive ? NSColor(srgbRed: 0.76, green: 0.14, blue: 0.18, alpha: 1)
                                : NSColor(srgbRed: 0.03, green: 0.35, blue: 0.82, alpha: 1)
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        let label = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white
        ])
        let hint = NSAttributedString(string: "Tab ⇥", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color
        ])
        let width = ceil(hint.size().width) + 10
        let x = round((bounds.width - label.size().width - width - 7) / 2)
        label.draw(at: CGPoint(x: x, y: round((bounds.height - label.size().height) / 2)))
        let key = CGRect(x: bounds.maxX - x - width, y: bounds.midY - 10, width: width, height: 20)
        NSColor.white.withAlphaComponent(0.94).setFill()
        NSBezierPath(roundedRect: key, xRadius: 5, yRadius: 5).fill()
        hint.draw(at: CGPoint(x: key.minX + 5, y: round((bounds.height - hint.size().height) / 2)))
    }
}

/// Key only while explicitly reviewing. Never use an NSButton action or a
/// default key equivalent as approval evidence.
@MainActor
final class ReviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private let approve = CommitButton()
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
        let size = CGSize(width: 268, height: 108)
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
        let card = NSBox(frame: CGRect(origin: .zero, size: size))
        card.boxType = .custom
        card.borderWidth = 0
        card.titlePosition = .noTitle
        card.contentViewMargins = .zero
        card.fillColor = .windowBackgroundColor
        card.cornerRadius = 16
        contentView = card
        let summary = effect.summary
        let title = NSTextField(labelWithString: summary.title)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.frame = NSRect(x: 16, y: 75, width: 236, height: 20)
        let detail = NSTextField(labelWithString: summary.detail)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.frame = NSRect(x: 16, y: 55, width: 236, height: 18)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelReview))
        cancel.isBordered = false
        cancel.frame = NSRect(x: 14, y: 13, width: 94, height: 34)
        approve.title = summary.action
        approve.setAccessibilityLabel(summary.action + " (Tab)")
        approve.destructive = effect == .deletion
        approve.frame = NSRect(x: 119, y: 13, width: 135, height: 34)
        for view in [title, detail, cancel, approve] { card.contentView!.addSubview(view) }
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
