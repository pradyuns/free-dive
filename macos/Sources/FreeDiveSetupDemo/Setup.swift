import Foundation

// Closed demo inventory. Raw endpoint URLs, provider errors and keys never enter view state.
enum Scope: String, CaseIterable {
    case mail = "Mail", notes = "Notes"
    var symbol: String { self == .mail ? "envelope" : "note.text" }
}
enum Provider: String, CaseIterable {
    case stream = "Cove · Live audio", relay = "Reef · Local transcript"
}

enum Health: String, CaseIterable {
    case screen = "Screen Recording", access = "Accessibility", microphone = "Microphone"
    case monitor = "Input monitor", offline = "Provider offline", privacy = "Private step"

    var title: String {
        switch self {
        case .screen, .access, .microphone: "Access changed"
        case .monitor: "Controls paused"
        case .offline: "Connection lost"
        case .privacy: "Over to you"
        }
    }
    var remedy: String {
        switch self {
        case .screen, .access, .microphone:
            "Enable \(rawValue) for Free Dive in System Settings → Privacy & Security. Reopen Free Dive if macOS asks."
        case .monitor:
            "Free Dive can’t detect when you take control. Check Input Monitoring in System Settings, then restart Free Dive."
        case .offline:
            "Check your connection and provider settings. Check the app for any changes before trying again."
        case .privacy:
            "Finish the private step yourself. Return to a safe window before starting again."
        }
    }
}

struct Setup {
    private(set) var scope: Scope?
    private(set) var provider = Provider.stream
    private(set) var voice = false
    private(set) var available = Set<Health>()
    private(set) var faults = Set<Health>()
    private(set) var id = UUID()
    private(set) var running = false
    private(set) var cost: UInt64?
    private(set) var restarted = false

    var required: [Health] { [.screen, .access] + (voice ? [.microphone] : []) }
    var missing: [Health] { required.filter { !available.contains($0) } }
    var issue: Health? { Health.allCases.first(where: faults.contains) }
    var ready: Bool { scope != nil && missing.isEmpty && faults.isEmpty }
    var microphoneOn: Bool { running && voice }
    var disclosure: String {
        guard let scope else { return "Choose one window to see what your provider will receive." }
        let input = !voice ? "typed instructions" : provider == .stream ? "microphone audio" : "a locally generated transcript"
        let name = provider == .stream ? "Cove" : "Reef"
        return "\(name) receives \(input) and masked images of the selected \(scope.rawValue) window."
    }

    mutating func stop() {
        id = UUID()
        running = false
        cost = nil
        restarted = false
    }
    mutating func select(_ window: Scope) { stop(); scope = window }
    mutating func setVoice(_ enabled: Bool) { stop(); voice = enabled }
    mutating func choose(_ choice: Provider) { stop(); provider = choice }

    mutating func start() {
        guard ready, !running else { return }
        id = UUID()
        running = true
        restarted = false
    }

    mutating func receive(costMicros: UInt64?, session: UUID) {
        guard running, session == id else { return }
        cost = costMicros
    }

    // Only the demo can synthesize permission and health observations.
    mutating func grantRequired() {
        guard !running, faults.isEmpty, scope != nil else { return }
        available.formUnion(required)
    }
    mutating func simulate(_ issue: Health) {
        if issue == .microphone && !voice { return }
        stop()
        faults.insert(issue)
        available.remove(issue)
    }
    mutating func clear(_ fault: Health) {
        guard faults.remove(fault) != nil else { return }
        if required.contains(fault) { available.insert(fault) }
        restarted = faults.isEmpty
    }
}
