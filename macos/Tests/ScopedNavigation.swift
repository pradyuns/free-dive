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
                            scrollbar: 3, position: position, emptyEditor: nil)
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
                         scrollbar: 3, position: position, emptyEditor: nil, windowIdentity: window)
        }
        let before = state()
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
