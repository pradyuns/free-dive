// Offline only. Compile with DesktopPlan.swift, MacSurface.swift and PilotVisual.swift.
import ApplicationServices
import Foundation

private actor DelayedSurface: DesktopSurface {
    private(set) var dispatched = 0
    private var position = 0.5

    func inspect() -> DesktopState {
        // Simulate a blocking read that returns the expected result too late.
        if dispatched > 0 { Thread.sleep(forTimeInterval: 0.5) }
        return DesktopState(title: "A", document: 7, tabs: [], selection: nil,
                            scrollbar: 3, position: position, emptyEditor: nil, scrollStep: 0.15)
    }

    func perform(_ step: DesktopStep, before: DesktopState, target: Double) {
        dispatched += 1
        position = target
    }

    func write(_ text: String, before: DesktopState) { preconditionFailure() }
}

@main
enum ScopedNavigationChecks {
    private enum Fault: Error { case checkFailed }

    private static func checkScope() throws {
        // Simulate missing leaf attributes, failed subtrees and corrupt tab lists.
        guard try MacSurface.elements(.attributeUnsupported, nil).isEmpty,
              try MacSurface.elements(.noValue, nil).isEmpty else { throw Fault.checkFailed }
        for (status, raw, required) in [(AXError.cannotComplete, nil as CFTypeRef?, false),
                                        (.noValue, nil, true), (.success, nil, false),
                                        (.success, ["invalid"] as NSArray, false)] {
            do {
                _ = try MacSurface.elements(status, raw, required: required)
                throw Fault.checkFailed
            } catch DesktopError.unavailable {}
        }
        let chain = ["AXWindow", "AXSplitGroup", "AXTabGroup", "AXGroup"]
        func bridge(_ kind: PilotTarget = .safari, path: [String]? = nil, role: String = "AXGroup",
                    children: [String] = ["AXScrollArea"], app: Bool = true, window: Bool = true) -> Bool {
            MacSurface.allowsPageBridge(kind, path: path ?? chain, role: role, children: children,
                                        sameApp: app, sameWindow: window)
        }
        guard bridge(), !bridge(.textEdit), !bridge(path: chain + ["AXWebArea"]),
              !bridge(role: "AXButton"), !bridge(children: ["AXRadioButton"]),
              !bridge(children: ["AXScrollArea", "AXGroup"]), !bridge(app: false),
              !bridge(window: false) else { throw Fault.checkFailed }
        let window = UUID()
        func state(_ title: String = "A", selection: Int = 0, position: Double = 0.5) -> DesktopState {
            DesktopState(title: title, document: 7, tabs: [1, 2], selection: selection,
                         scrollbar: 3, position: position, emptyEditor: nil, windowIdentity: window, scrollStep: 0.15)
        }
        let before = state()
        // A command should move most of a viewport, without skipping unseen
        // content or claiming movement when the document fits in the window.
        for (viewport, content) in [(807.0, 10_016.0), (354, 3_913), (700, 910), (700, 30_000_000)] {
            var page = state(position: 0)
            page.scrollStep = DesktopState.pageStep(viewport: viewport, content: content)
            let fraction = try page.destination(.down)
            let moved = fraction * (content - viewport)
            guard abs(moved - min(0.8 * viewport, content - viewport)) < 0.001 else { throw Fault.checkFailed }
            var result = DesktopState(title: page.title, document: page.document, tabs: page.tabs,
                selection: page.selection, scrollbar: page.scrollbar, position: fraction, emptyEditor: nil,
                windowIdentity: window, scrollStep: page.scrollStep)
            guard result.verifies(.down, from: page, target: fraction),
                  try result.destination(.up) == 0 else { throw Fault.checkFailed }
            result.scrollStep = nil
            guard !result.verifies(.down, from: page, target: fraction),
                  (try? result.destination(.up)) == nil else { throw Fault.checkFailed }
        }
        for (v, c) in [(0.0, 4.0), (-10, 1), (40, 20), (1, 1), (20, .infinity), (.nan, 120)] {
            guard DesktopState.pageStep(viewport: v, content: c) == nil else { throw Fault.checkFailed }
        }
        guard MacSurface.matchesVisualScope(before, windowID: 4, fresh: state(position: 0.7), currentID: 4),
              !MacSurface.matchesVisualScope(before, windowID: 4, fresh: before, currentID: 5),
              !MacSurface.matchesVisualScope(before, windowID: 4, fresh: before, currentID: nil),
              !MacSurface.matchesVisualScope(before, windowID: 4, fresh: state("B"), currentID: 4)
        else { throw Fault.checkFailed }
        var switched = state("B", selection: 1)
        guard state(position: 0.65).verifies(.down, from: before, target: 0.65),
              !state("B", position: 0.65).verifies(.down, from: before, target: 0.65),
              !switched.sameScope(as: before),
              switched.verifies(.next, from: before, target: 1) else { throw Fault.checkFailed }
        switched.windowIdentity = UUID()
        guard !switched.verifies(.next, from: before, target: 1) else { throw Fault.checkFailed }
    }

    @MainActor
    static func main() async throws {
        try PilotVisual.check()
        try checkScope()
        let surface = DelayedSurface()
        do {
            _ = try await DesktopPlan.execute([.down, .down], on: surface, starting: surface.inspect()) { _ in
                preconditionFailure("Late verification reported as successful")
            }
            throw Fault.checkFailed
        } catch DesktopError.unverified {}
        guard await surface.dispatched == 1 else { throw Fault.checkFailed }
        print("Scoped navigation and visual checks passed")
    }
}
