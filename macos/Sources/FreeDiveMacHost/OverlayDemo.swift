import AppKit
import FreeDiveMacCore
import SwiftUI

/// Developer-only fixture. No live capture, input posting, executor or provider.
@MainActor
final class OverlayDemo: NSObject, NSWindowDelegate {
    private let directory: URL
    private let ink = OverlayPanelManager()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 370),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let strip = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private let caption = NSTextField(labelWithString: "")
    private let target = NSButton()
    private let options = NSPopUpButton()
    private var review: ReviewPanel?
    private var revision = 0
    private var status: SessionStatus = .listening
    private var effect: ReviewEffect { ReviewEffect.allCases[options.indexOfSelectedItem] }

    init(directory: URL) {
        self.directory = directory
        super.init()
    }

    func run() {
        window.title = "Free Dive · Local simulation only"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        strip.isOpaque = false
        strip.backgroundColor = .clear
        strip.hasShadow = false
        strip.hidesOnDeactivate = false
        strip.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        strip.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let title = NSTextField(labelWithString: "Bloom")
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        title.frame = NSRect(x: 26, y: 300, width: 160, height: 36)
        let note = NSTextField(labelWithString: "Sample data only. Nothing is captured, sent, charged or deleted.")
        note.frame = NSRect(x: 26, y: 271, width: 555, height: 22)
        note.textColor = .secondaryLabelColor
        options.addItems(withTitles: ["Email", "Message", "Payment", "Deletion"])
        options.target = self
        options.action = #selector(selectEffect)
        options.frame = NSRect(x: 22, y: 171, width: 155, height: 32)
        target.target = self
        target.action = #selector(requestReview)
        target.bezelStyle = .rounded
        target.frame = NSRect(x: 433, y: 168, width: 165, height: 36)
        caption.frame = NSRect(x: 26, y: 222, width: 575, height: 23)
        let content = window.contentView!
        for view in [title, note, options, target, caption] { content.addSubview(view) }
        let choices: [(String, SessionStatus)] = [
            ("Listen", .listening), ("Annotate", .acting), ("Clarify", .clarify), ("Take over", .takeover),
            ("Pause", .paused), ("Private", .privacy), ("Unverified", .uncertain), ("Stop", .stopped)
        ]
        for (index, item) in choices.enumerated() {
            let button = NSButton(title: item.0, target: self, action: #selector(simulate(_:)))
            button.tag = SessionStatus.allCases.firstIndex(of: item.1)!
            button.frame = NSRect(x: 22 + index % 4 * 145, y: 96 - index / 4 * 44, width: 140, height: 34)
            content.addSubview(button)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.makeKeyAndOrderFront(nil)
        selectEffect()
    }

    @objc private func selectEffect() {
        target.title = "Review " + effect.summary.action.lowercased()
        show(.listening)
    }

    @objc private func simulate(_ button: NSButton) { show(SessionStatus.allCases[button.tag]) }
    @objc private func screenChange() { show(.paused) }

    private func show(_ next: SessionStatus) {
        revision += 1
        let old = review
        review = nil
        old?.cancelReview()
        status = next
        target.isEnabled = [.listening, .acting].contains(next)
        caption.stringValue = switch next {
        case .listening, .approval:
            switch effect {
            case .email: "Field notes   ·   Hi Chandhan, here are the notes from today’s walk."
            case .message: "Meet at the trailhead?"
            case .payment, .deletion: effect.summary.detail
            }
        case .acting: "Sample attachment · Field notes.pdf"
        case .complete: "Simulated result only · " + effect.summary.action
        case .clarify: "Which Chandhan?  ·  Chandhan K. (Free Dive)  /  Chandhan R. (Studio)"
        default: next.rawValue
        }
        if [.stopped, .privacy, .paused, .takeover].contains(next) {
            ink.removeAll()
        } else {
            if ink.panels.isEmpty { ink.install(directory: directory, visible: true) }
            for surface in ink.surfaces.values {
                surface.onReady = nil
                surface.draw(["op": "clear_ink"])
            }
        }
        guard next != .stopped, let screen = window.screen else {
            strip.orderOut(nil)
            return
        }
        let content = NSHostingView(rootView: SessionStrip(status: next, scope: "Demo") { [weak self] in
            self?.show(.stopped)
        })
        strip.contentView = content
        let size = content.fittingSize
        strip.setFrame(NSRect(x: screen.visibleFrame.midX - size.width / 2,
                              y: screen.visibleFrame.maxY - size.height - 6,
                              width: size.width, height: size.height), display: true)
        strip.orderFrontRegardless()
        if next == .acting { annotate() }
    }

    private func annotate() {
        let frame = window.convertToScreen(caption.convert(caption.bounds, to: nil))
        let rect = MacCoordinateTransform.livePrimaryDisplay().topLeftRect(fromAppKit: frame).insetBy(dx: -5, dy: -5)
        let box: [String: CGFloat] = ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        for surface in ink.surfaces.values {
            surface.onReady = { [weak surface] in
                surface?.draw(["op": "draw_vector", "id": "attachment", "bounds": box,
                               "shapes": [["kind": "rect", "color": "blue", "bounds": box] as [String: Any]]])
            }
            if surface.ready { surface.onReady?() }
        }
    }

    @objc private func requestReview() {
        guard target.isEnabled, let screen = window.screen else { return }
        let anchor = window.convertToScreen(target.convert(target.bounds, to: nil))
        show(.approval)
        let expected = revision
        // Fixture events can only resolve to .simulated, never .approved.
        guard let panel = ReviewPanel(effect: effect, target: anchor, visible: screen.visibleFrame,
                                      tag: 0x4644_5052_4F42_4538,
                                      currentRevision: { [weak self] in self?.revision ?? -1 },
                                      verify: { _ in .fixture }) else { return show(.paused) }
        review = panel
        panel.present { [weak self] decision in
            guard let self, revision == expected else { return }
            review = nil
            show(decision == .simulated ? .complete : .paused)
        }
    }

    func windowDidMove(_ notification: Notification) {
        if review != nil || status == .acting { show(.paused) }
    }

    func windowDidChangeScreen(_ notification: Notification) { show(.paused) }
    func windowWillMiniaturize(_ notification: Notification) { show(.paused) }

    func windowWillClose(_ notification: Notification) {
        show(.stopped)
        NSApp.terminate(nil)
    }
}
