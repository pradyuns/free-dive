import CoreGraphics
import FreeDiveMacCore
import ScreenCaptureKit

/// One explicit window selection per session. CHA-13 supplies the trusted
/// scope reader and consumes prepared bytes directly at the handoff.
@MainActor
final class SelectedWindowCapture {
    private let gate: WindowCaptureGate
    private let readScope: () -> CaptureScope?
    private var serial: UInt64 = 0
    private var acquiring = false

    init(selection: CaptureWindow, readScope: @escaping () -> CaptureScope?) {
        gate = WindowCaptureGate(selected: selection)
        self.readScope = readScope
    }

    /// Also call on every host policy transition, including a tab change
    /// that is reversed while ScreenCaptureKit is still running.
    func refreshPolicy() {
        guard let scope = readScope() else { return gate.suspend() }
        serial += 1
        gate.observe(scope, sequence: serial)
    }

    func userRequestedResume() {
        gate.requestResume()
        refreshPolicy()
    }

    /// No screen discovery, permission prompts, display fallback or child
    /// windows. Older macOS versions cannot explicitly disable child windows.
    enum CaptureStatus { case busy, blocked, processed }

    func capture(_ source: SCWindow, crop: CGRect?, speechOnset: Bool) async -> CaptureStatus {
        guard !acquiring else { return .busy }
        guard #available(macOS 14.2, *), CGPreflightScreenCaptureAccess() else { return block() }
        refreshPolicy()
        guard let ticket = gate.begin() else { return .blocked }
        let scope = ticket.scope
        guard source.windowID == scope.window.id,
              source.owningApplication?.processID == scope.window.pid,
              source.isOnScreen, source.frame == scope.frame else { return block() }
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let width = (scope.frame.width * scope.scale).rounded()
        let height = (scope.frame.height * scope.scale).rounded()
        guard CGFloat(filter.pointPixelScale) == scope.scale,
              (1...16384).contains(width), (1...16384).contains(height),
              width * height <= 40_000_000 else { return block() }
        let config = SCStreamConfiguration()
        config.width = Int(width)
        config.height = Int(height)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        acquiring = true
        defer { acquiring = false }
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try Task.checkCancellation()
            refreshPolicy()
            try await gate.stage(image, ticket: ticket, crop: crop, speechOnset: speechOnset)
            try Task.checkCancellation()
            return .processed
        } catch {
            return block()
        }
    }

    private func block() -> CaptureStatus {
        gate.suspend()
        return .blocked
    }

    func take(_ destination: CaptureDestination) -> PreparedCapture? {
        guard CGPreflightScreenCaptureAccess() else {
            gate.suspend()
            return nil
        }
        refreshPolicy()
        return gate.take(destination)
    }
}
