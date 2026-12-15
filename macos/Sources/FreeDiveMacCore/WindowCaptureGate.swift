import CoreGraphics
import Foundation

// Internal to this Swift package. This is not the Swift–Rust wire format.
package struct CaptureWindow: Equatable, Sendable {
    package let id: CGWindowID
    package let pid: pid_t

    package init(id: CGWindowID, pid: pid_t) {
        self.id = id
        self.pid = pid
    }
}

package struct CaptureElement: Equatable, Sendable {
    package let window: CaptureWindow
    package let id: UInt64
    package let bounds: CGRect

    package init(window: CaptureWindow, id: UInt64, bounds: CGRect) {
        self.window = window
        self.id = id
        self.bounds = bounds
    }
}

package enum CaptureSensitivity: Sendable {
    case safe, credential, paymentAuthentication, protectedTab, unknown
}

/// Host inventory in global top-left points. Do not accept model-provided safety claims.
/// Generation covers the selected document, window inventory and sensitivity policy.
package struct CaptureScope: Equatable, Sendable {
    package var window: CaptureWindow
    package var generation: UInt64
    package var tab: UInt64
    package var frame: CGRect
    package var scale: CGFloat
    package var masks: [CGRect]
    package var elements: [CaptureElement]
    package var sensitivity: CaptureSensitivity

    package init(window: CaptureWindow, generation: UInt64, tab: UInt64, frame: CGRect, scale: CGFloat,
                 masks: [CGRect], elements: [CaptureElement], sensitivity: CaptureSensitivity) {
        self.window = window
        self.generation = generation
        self.tab = tab
        self.frame = frame
        self.scale = scale
        self.masks = masks
        self.elements = elements
        self.sensitivity = sensitivity
    }

    /// Use the same bounded native grid for acquisition and raster validation.
    package var nativeSize: (width: Int, height: Int)? {
        let width = (frame.width * scale).rounded()
        let height = (frame.height * scale).rounded()
        guard (1...16_384).contains(width), (1...16_384).contains(height),
              width * height <= 40_000_000 else { return nil }
        return (Int(width), Int(height))
    }

    fileprivate func safe(for selected: CaptureWindow) -> Bool {
        window == selected && window.pid > 0 && window.pid != getpid() && window.id != 0
            && sensitivity == .safe && frame.validCaptureRect && scale.isFinite && scale > 0
            && masks.count <= 256 && masks.allSatisfy(\.validCaptureRect)
            && elements.count <= 4096 && elements.allSatisfy {
                $0.window == selected && $0.id != 0 && $0.bounds.validCaptureRect && frame.contains($0.bounds)
            }
    }
}

extension CGRect {
    var validCaptureRect: Bool {
        origin.x.isFinite && origin.y.isFinite && width.isFinite && height.isFinite
            && size.width > 0 && size.height > 0 && maxX.isFinite && maxY.isFinite
            && !isInfinite && !isNull
    }
}

/// Fixed for the lifetime of a selection and its delivery history.
package enum OverviewSizing: Sendable {
    case compact
    case logicalPoints

    func supports(_ scope: CaptureScope) -> Bool {
        guard self == .logicalPoints else { return true }
        let frame = scope.frame
        // Require a whole-point window on a known native grid. Never round
        // the origin, resize to a budget, or enlarge an undersampled image.
        return (scope.scale == 1 || scope.scale == 2)
            && Int32(exactly: frame.minX) != nil && Int32(exactly: frame.minY) != nil
            && Int32(exactly: frame.width) != nil && Int32(exactly: frame.height) != nil
            && scope.nativeSize != nil
    }
}

package enum CaptureDestination { case upload, prefill }

package struct CaptureTicket: Sendable {
    package let scope: CaptureScope
    fileprivate let sequence: UInt64
    fileprivate let id = UUID()
}

package struct PreparedCapture: Sendable {
    package let windowBounds: CGRect
    package let overview: Data
    package let detail: Data?
    package let cropBounds: CGRect?
    package let elements: [CaptureElement]
    package let generation: UInt64
    package let masks: [CGRect]
}

/// Single selection per session. The host must publish transitions even if
/// the window switches back before an asynchronous screenshot returns.
@MainActor
package final class WindowCaptureGate {
    private let selected: CaptureWindow
    private let overviewSizing: OverviewSizing
    private var sequence: UInt64?
    private var generation: UInt64 = 0
    private var scope: CaptureScope?
    package private(set) var isSuspended = false
    private var resumeRequested = false
    private var active: UUID?
    private var stagedAt: UInt64?
    private var queued: [CaptureDestination: PreparedCapture] = [:]
    private var delivered: [CaptureDestination: FrameFingerprint] = [:]
    private var fingerprint: FrameFingerprint?

    package init(selected: CaptureWindow, overviewSizing: OverviewSizing = .compact) {
        self.selected = selected
        self.overviewSizing = overviewSizing
    }

    private func invalidate(keepDeliveries: Bool = false) {
        active = nil
        queued.removeAll()
        if !keepDeliveries { delivered.removeAll() }
        fingerprint = nil
        stagedAt = nil
        scope = nil
    }

    package func suspend() {
        invalidate()
        isSuspended = true
        resumeRequested = false
    }

    package func requestResume() {
        if isSuspended { resumeRequested = true }
    }

    package func observe(_ next: CaptureScope, sequence serial: UInt64) {
        guard sequence.map({ serial > $0 }) ?? true else { return }
        sequence = serial
        guard next.generation >= generation else { return suspend() }
        generation = next.generation
        guard next.safe(for: selected), overviewSizing.supports(next) else { return suspend() }
        if isSuspended {
            guard resumeRequested else { return }
            isSuspended = false
            resumeRequested = false
        }
        if var previous = scope, previous != next {
            // Always discard in-flight work. For AX-only changes the raster
            // fingerprint compares visible elements after masking off-main.
            previous.elements = next.elements
            invalidate(keepDeliveries: previous == next)
        }
        scope = next
    }

    package func begin() -> CaptureTicket? {
        guard let scope, let sequence, !isSuspended else { return nil }
        let ticket = CaptureTicket(scope: scope, sequence: sequence)
        active = ticket.id
        queued.removeAll()
        return ticket
    }

    /// Only a known cancellation or optional request error can skip a frame.
    /// Never clear a newer ticket or release an intervening privacy latch.
    package func skipIfRecoverable(_ error: Error, ticket: CaptureTicket) -> Bool {
        guard error is CancellationError || error as? CaptureFailure == .invalidCrop else {
            suspend()
            return false
        }
        if active == ticket.id { active = nil }
        return !isSuspended
    }

    package enum StageCheckpoint { case prepared, encoded }

    /// Require a second observation after acquisition, then recheck the ticket
    /// after background processing. Starting a newer capture supersedes this one.
    package func stage(_ raw: CGImage, ticket: CaptureTicket, crop: CGRect?, speechOnset: Bool,
                       checkpoint: (StageCheckpoint) -> Void = { _ in }) async throws {
        guard active == ticket.id, let sequence, sequence > ticket.sequence else { return }
        let result = try await CaptureRaster.prepare(raw, scope: ticket.scope, crop: crop, sizing: overviewSizing)
        checkpoint(.prepared)
        guard active == ticket.id else { return }
        let destinations = [CaptureDestination.upload, .prefill].filter {
            speechOnset || delivered[$0] != result.fingerprint
        }
        guard !destinations.isEmpty else {
            active = nil
            return
        }
        try Task.checkCancellation()
        let frame = try await result.encode()
        checkpoint(.encoded)
        try Task.checkCancellation()
        guard active == ticket.id else { return }
        active = nil
        fingerprint = result.fingerprint
        stagedAt = self.sequence
        for destination in destinations { queued[destination] = frame }
    }

    /// Consume immediately at the local handoff. No second queue of unchecked bytes.
    package func take(_ destination: CaptureDestination) -> PreparedCapture? {
        guard let sequence, let stagedAt, sequence > stagedAt,
              let frame = queued.removeValue(forKey: destination) else { return nil }
        delivered[destination] = fingerprint
        return frame
    }
}
