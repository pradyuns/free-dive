import Foundation

enum DesktopStep: String, Sendable, CaseIterable {
    case up = "scroll up", down = "scroll down", next = "next tab", previous = "previous tab"
    var tab: Bool { self == .next || self == .previous }

    static func parse(_ text: String) -> [Self]? {
        var words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if words.hasSuffix(".") { words.removeLast() }
        let parts = words.components(separatedBy: " then ")
        let steps = parts.compactMap(Self.init(rawValue:))
        return (1...4).contains(parts.count) && steps.count == parts.count ? steps : nil
    }
}

// The title is for local confirmation only. Never log it or send it to a provider.
struct DesktopState: Equatable, Sendable {
    let title: String
    let document: Int
    let tabs: [Int]
    let selection: Int?
    let scrollbar: Int?
    let position: Double?
    let emptyEditor: Int?

    // One token per attached AX window. Control indices are local to that attachment.
    var windowIdentity: UUID? = nil
    var scrollStep: Double? = nil

    // Scrollbars expose a fraction of the scrollable range, which excludes
    // the visible part. Leave a fifth of the previous viewport in sight.
    static func pageStep(viewport: Double, content: Double) -> Double? {
        guard viewport.isFinite, content.isFinite, viewport > 0, content > viewport else { return nil }
        let fraction = 0.8 * viewport / (content - viewport)
        guard fraction.isFinite, fraction > 0 else { return nil }
        return min(1, fraction)
    }

    func sameScope(as other: Self) -> Bool {
        windowIdentity == other.windowIdentity && title == other.title && document == other.document &&
            tabs == other.tabs && selection == other.selection
    }

    func destination(_ step: DesktopStep) throws -> Double {
        if step.tab {
            guard Set(tabs).count == tabs.count, let selection, tabs.indices.contains(selection) else { throw DesktopError.unavailable }
            let next = selection + (step == .next ? 1 : -1)
            guard tabs.indices.contains(next) else { throw DesktopError.boundary }
            return Double(next)
        }
        guard let position, scrollbar != nil, (0...1).contains(position),
              let scrollStep, scrollStep > 0, scrollStep <= 1 else { throw DesktopError.unavailable }
        let next = min(1, max(0, position + (step == .down ? scrollStep : -scrollStep)))
        guard abs(next - position) > 0.00000001 else { throw DesktopError.boundary }
        return next
    }

    func verifies(_ step: DesktopStep, from before: Self, target: Double) -> Bool {
        guard windowIdentity == before.windowIdentity, (try? before.destination(step)) == target else { return false }
        // Selecting another tab can legitimately replace the document and its title.
        if step.tab { return tabs == before.tabs && selection == Int(target) }
        guard let position, let old = before.position else { return false }
        return sameScope(as: before) && (0...1).contains(position) &&
            scrollbar == before.scrollbar && scrollStep == before.scrollStep &&
            abs(position - target) < min(0.015, abs(target - old) / 5)
    }
}

enum DesktopError: String, Error {
    case permission = "Allow Accessibility for Free Dive in System Settings, then connect again."
    case window = "Open one standard window in the selected app and connect again."
    case changed = "The target changed. Reconnect before continuing."
    case unavailable = "No unique supported control here. Try TextEdit or a standard tab bar."
    case boundary = "Already at the edge. No change made."
    case unverified = "Couldn’t verify the change. Check the window before retrying."
    case notEmpty = "Use an empty, unsaved TextEdit document."
}

protocol DesktopSurface: Actor {
    func inspect() throws -> DesktopState
    func perform(_ step: DesktopStep, before: DesktopState, target: Double) throws
    func write(_ text: String, before: DesktopState) throws
}

enum DesktopPlan {
    static func execute(_ steps: [DesktopStep], on surface: any DesktopSurface, starting: DesktopState,
                        verified: @MainActor @Sendable (Int) -> Void) async throws -> DesktopState {
        guard (1...4).contains(steps.count) else { throw DesktopError.unavailable }
        var state = starting
        for (index, step) in steps.enumerated() {
            try Task.checkCancellation()
            let target = try state.destination(step)
            try await surface.perform(step, before: state, target: target)
            let end = ContinuousClock.now + .milliseconds(450)
            while true {
                try Task.checkCancellation()
                let observed: DesktopState
                do { observed = try await surface.inspect() }
                catch {
                    try Task.checkCancellation()
                    throw DesktopError.unverified
                }
                try Task.checkCancellation()
                guard ContinuousClock.now < end else { throw DesktopError.unverified }
                if observed.verifies(step, from: state, target: target) {
                    state = observed
                    break
                }
                guard observed == state else { throw DesktopError.unverified }
                try await Task.sleep(for: .milliseconds(20))
            }
            try Task.checkCancellation()
            await verified(index + 1)
        }
        return state
    }
}
