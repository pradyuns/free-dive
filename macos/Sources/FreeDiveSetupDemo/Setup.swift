import Foundation
import Observation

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

enum Surface { case setup, launcher, strip, recovery }

enum Activation { case quick, continuous }

@MainActor @Observable
final class Setup {
    private let store: UserDefaults?
    private static let key = "FreeDive.SetupDemo.preferences.v1"
    private(set) var scope: Scope? = .mail // verified foreground fixture
    private(set) var provider = Provider.stream
    private(set) var voice = false
    private(set) var settings = true
    private(set) var configured = false
    private(set) var available = Set<Health>()
    private(set) var faults = Set<Health>()
    private(set) var id = UUID()
    private(set) var mode: Activation?
    private(set) var cost: UInt64?
    private var previous: (Provider, Bool)?
    var surface: Surface {
        if issue != nil { return .recovery }
        if settings { return .setup }
        return running ? .strip : .launcher
    }
    private var held = false
    var shortcutAvailable = true

    init(store: UserDefaults? = nil) {
        self.store = store
        guard let values = store?.dictionary(forKey: Self.key),
              let name = values["provider"] as? String, let profile = Provider(rawValue: name),
              let enabled = values["voice"] as? Bool else { return }
        provider = profile
        voice = enabled
        configured = true
        settings = false
        // This demo assumes a healthy Mac at launch. Never persist TCC state.
        available = Set(required)
    }

    var required: [Health] { [.screen, .access] + (voice ? [.microphone] : []) }
    var missing: [Health] { required.filter { !available.contains($0) } }
    var issue: Health? { Health.allCases.first(where: faults.contains) }
    var ready: Bool { !settings && configured && scope != nil && missing.isEmpty && faults.isEmpty }
    var running: Bool { mode != nil }
    var microphoneOn: Bool { running && voice }
    var disclosure: String {
        let input = !voice ? "typed instructions" : provider == .stream ? "microphone audio" : "a local transcript"
        let name = provider == .stream ? "Cove" : "Reef"
        return "\(name) receives \(input) and masked images of the active window while Free Dive is on."
    }

    func openSettings() {
        guard surface == .launcher else { return }
        previous = (provider, voice)
        settings = true
    }
    func cancelSettings() {
        guard let previous else { return }
        (provider, voice) = previous
        self.previous = nil
        settings = false
    }
    func setVoice(_ enabled: Bool) { if settings { voice = enabled } }
    func choose(_ choice: Provider) { if settings { provider = choice } }
    func save() {
        guard settings, missing.isEmpty, faults.isEmpty else { return }
        previous = nil
        store?.set(["provider": provider.rawValue, "voice": voice], forKey: Self.key)
        configured = true
        settings = false
    }

    func stop() {
        id = UUID()
        mode = nil
        cost = nil
    }
    func start() {
        guard ready, !running else { return }
        id = UUID()
        mode = .continuous
    }
    func press() {
        guard !held else { return }
        held = true
        guard shortcutAvailable, ready, !running else { return }
        id = UUID()
        mode = .quick
    }
    func release() {
        held = false
        if mode == .quick { stop() }
    }
    func focus(_ eligible: Scope?) {
        guard scope != eligible else { return }
        scope = eligible
        id = UUID() // invalidate old target evidence
        if eligible == nil { stop() }
    }
    func receive(costMicros: UInt64?, session: UUID) {
        guard running, session == id else { return }
        cost = costMicros
    }

    // Only the demo can synthesize permission and health observations.
    func grantRequired() {
        guard settings, faults.isEmpty else { return }
        available.formUnion(required)
    }
    func simulate(_ issue: Health) {
        if issue == .microphone && !voice { return }
        stop()
        faults.insert(issue)
        available.remove(issue)
    }
    func clear(_ fault: Health) {
        guard faults.remove(fault) != nil else { return }
        if required.contains(fault) { available.insert(fault) }
    }
}
