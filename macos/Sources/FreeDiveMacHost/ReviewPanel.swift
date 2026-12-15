import AppKit
import FreeDiveMacCore

import SwiftUI

/// The fixture reserves space below the draft. Keep the cue and both hit
/// targets inside one native panel, independent of the web ink canvas.
struct ApprovalCue: View {
    let effect: ReviewEffect
    static let size = CGSize(width: 270, height: 100)
    static let action = CGRect(x: 150, y: 6, width: 112, height: 34)
    static let hint = CGRect(x: 38, y: 59, width: 168, height: 34)
    static let cancel = CGRect(x: 72, y: 6, width: 68, height: 34)

    var body: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 7) {
                Text("Press")
                Text("Tab ⇥").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color(red: 0.27, green: 0.18, blue: 0.07), in: RoundedRectangle(cornerRadius: 5))
                Text("to " + effect.action.lowercased())
            }.font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(red: 0.27, green: 0.18, blue: 0.07))
                .frame(width: Self.hint.width, height: Self.hint.height)
                .background(Color(red: 1, green: 0.94, blue: 0.71), in: RoundedRectangle(cornerRadius: 11))
                .rotationEffect(.degrees(-1))
                .position(x: Self.hint.midX, y: Self.size.height - Self.hint.midY)
            Path { p in
                p.move(to: CGPoint(x: 204, y: 24))
                p.addQuadCurve(to: CGPoint(x: 239, y: 50), control: CGPoint(x: 235, y: 21))
                p.move(to: CGPoint(x: 230, y: 43))
                p.addLine(to: CGPoint(x: 239, y: 50))
                p.addLine(to: CGPoint(x: 245, y: 40))
            }.stroke(.orange, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            Text("Cancel").foregroundStyle(.secondary)
                .position(x: Self.cancel.midX, y: Self.size.height - Self.cancel.midY)
            Text(effect == .payment ? "Pay $54.20" : effect.action).fontWeight(.semibold)
                .foregroundStyle(.white).frame(width: Self.action.width, height: Self.action.height)
                .background(effect == .deletion ? Color.red : Color.blue, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 12).inset(by: -4).stroke(.orange, lineWidth: 2))
                .position(x: Self.action.midX, y: Self.size.height - Self.action.midY)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(effect.description + ". Press Tab to approve or Escape to cancel.")
    }
}

/// Key only while explicitly reviewing. Never use an NSButton action or a
/// default key equivalent as approval evidence.
@MainActor
final class ReviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private var pending: PendingApproval?
    private var heldTab = false
    private var heldMouse = false
    private var pressed: CGRect?
    private var expiry: Task<Void, Never>?
    private var completion: ((ApprovalDecision) -> Void)?
    private let verify: (CGEvent) -> GestureOrigin
    private let currentRevision: () -> Int
    private let tag: Int64

    init?(effect: ReviewEffect, target: CGRect, visible: CGRect, tag: Int64,
          currentRevision: @escaping () -> Int, verify: @escaping (CGEvent) -> GestureOrigin = { _ in .unverified }) {
        let size = ApprovalCue.size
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
        let view = NSHostingView(rootView: ApprovalCue(effect: effect))
        view.frame = CGRect(origin: .zero, size: size)
        contentView = view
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
        // Window coordinates are bottom-left AppKit points. A click must
        // begin and end on the same control. Never approve an intervening drag.
        let point = event.locationInWindow
        if event.type == .leftMouseDown {
            if ApprovalCue.cancel.contains(point) { return cancelReview() }
            pressed = [ApprovalCue.action, ApprovalCue.hint].first { $0.contains(point) }
        }
        if event.type == .leftMouseDragged { pressed = nil }
        let inside = mouse && pressed?.contains(point) == true
        if event.type == .leftMouseUp { pressed = nil }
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
