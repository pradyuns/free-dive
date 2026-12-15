import Foundation
import Observation

// Closed demo inventory. Keep raw provider errors and credentials out of the session model.
enum Scope: String, CaseIterable {
    case mail = "Mail", notes = "Notes"
    var symbol: String { self == .mail ? "envelope" : "note.text" }
}
enum Provider: String, CaseIterable {
    case chatGPT = "ChatGPT", openAI = "OpenAI API", anthropic = "Anthropic", openRouter = "OpenRouter"

    var keyURL: URL? {
        switch self {
        case .chatGPT: nil
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .anthropic: URL(string: "https://console.anthropic.com/settings/keys")
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")
        }
    }
}

enum Page: String, CaseIterable {
    case home = "Home", provider = "Provider", voice = "Voice & shortcuts", permissions = "Permissions"
    var icon: String {
        switch self {
        case .home: "house"
        case .provider: "powerplug"
        case .voice: "mic"
        case .permissions: "checkmark.shield"
        }
    }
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

enum Surface { case setup, idle, active, recovery }

enum Activation { case quick, continuous }

@MainActor @Observable
final class Setup {
    private(set) var page = Page.provider
    private(set) var connecting = false
    private(set) var signInMessage: String?
    private let keys: ProviderKeys
    private(set) var hasKey = false
    private(set) var keyError = false
    private let store: UserDefaults?
    private var savedAccount: Bool
    private static let key = "FreeDive.SetupDemo.preferences.v1"
    private(set) var scope: Scope? = .mail // verified foreground fixture
    private(set) var provider = Provider.chatGPT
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
        return running ? .active : .idle
    }
    private var held = false
    var shortcutAvailable = true

    init(store: UserDefaults? = nil, keys: ProviderKeys) {
        self.keys = keys
        hasKey = keys.contains(.chatGPT)
        self.store = store
        savedAccount = store?.string(forKey: "fd.oauth.client") != nil ||
            store?.string(forKey: "fd.oauth.subject") != nil
        guard let values = store?.dictionary(forKey: Self.key),
              let name = values["provider"] as? String, let profile = Provider(rawValue: name),
              let enabled = values["voice"] as? Bool else { return }
        provider = profile
        voice = enabled
        configured = true
        hasKey = keys.contains(provider)
        settings = !hasKey
        page = settings ? .provider : .home
        // This demo assumes a healthy Mac at launch. Never persist TCC state.
        available = Set(required)
    }

    var required: [Health] { [.screen, .access] + (voice ? [.microphone] : []) }
    var missing: [Health] { required.filter { !available.contains($0) } }
    var issue: Health? { Health.allCases.first(where: faults.contains) }
    var ready: Bool { !settings && hasKey && configured && scope != nil && missing.isEmpty && faults.isEmpty }
    var running: Bool { mode != nil }
    var microphoneOn: Bool { running && voice }
    var disclosure: String {
        let input = !voice ? "typed instructions" : provider == .openRouter ? "microphone audio" : "a local transcript"
        let name = provider.rawValue
        return "\(name) receives \(input) and masked images of the active window while Free Dive is on."
    }

    func navigate(_ destination: Page) {
        guard !running, !connecting, faults.isEmpty else { return }
        if destination == .home {
            if settings && hasKey && missing.isEmpty { save() }
            else if settings { cancelSettings() }
            return
        }
        if !settings { openSettings() }
        page = destination
    }

    var canDisconnectSavedAccount: Bool {
        provider == .chatGPT && !hasKey && !connecting && savedAccount
    }

    func saveLogin(_ credential: ChatGPTLogin.Credential) throws {
        try Task.checkCancellation()
        hasKey = keys.write(credential.record, for: .chatGPT)
        keyError = !hasKey
        guard hasKey else { return }
        store?.set(credential.client, forKey: "fd.oauth.client")
        store?.set(credential.subject, forKey: "fd.oauth.subject")
        savedAccount = true
    }

    func signIn() async {
        guard settings, provider == .chatGPT, !connecting, !hasKey else { return }
        if keys is MemoryKeys {
            hasKey = keys.write("preview", for: .chatGPT)
            return
        }
        connecting = true
        signInMessage = nil
        defer { connecting = false }
        do {
            guard let store else { throw LoginFailure.invalid }
            let credential = try await ChatGPTLogin.connect(defaults: store)
            try saveLogin(credential)
        } catch LoginFailure.noPlan {
            signInMessage = "ChatGPT plan access wasn’t granted. Check eligibility or choose an API key."
        } catch {
            signInMessage = "Sign-in didn’t finish. Please try again."
        }
    }

    func openSettings() {
        guard surface == .idle else { return }
        page = .provider
        previous = (provider, voice)
        settings = true
    }
    func cancelSettings() {
        guard !connecting, let previous else { return }
        (provider, voice) = previous
        self.previous = nil
        hasKey = keys.contains(provider)
        keyError = false
        settings = !hasKey
        page = settings ? .provider : .home
    }
    func setVoice(_ enabled: Bool) { if settings { voice = enabled } }
    func choose(_ choice: Provider) {
        guard settings, !connecting else { return }
        signInMessage = nil
        provider = choice
        hasKey = keys.contains(provider)
        keyError = false
    }
    func storeKey(_ input: String) -> Bool {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings, provider != .chatGPT, !key.isEmpty, key.utf8.count <= 4096,
              !key.contains(where: { $0.isWhitespace || $0.isNewline }),
              keys.write(key, for: provider) else {
            keyError = true
            return false
        }
        keyError = false
        hasKey = true
        return true
    }
    func removeKey() {
        guard settings, !connecting else { return }
        keyError = !keys.remove(provider)
        if !keyError {
            hasKey = false
            if provider == .chatGPT {
                signInMessage = nil
                savedAccount = false
                store?.removeObject(forKey: "fd.oauth.client")
                store?.removeObject(forKey: "fd.oauth.subject")
            }
        }
    }
    func save() {
        guard settings, !connecting, hasKey, missing.isEmpty, faults.isEmpty else { return }
        previous = nil
        store?.set(["provider": provider.rawValue, "voice": voice], forKey: Self.key)
        configured = true
        settings = false
        page = .home
    }

    func stop() {
        id = UUID()
        mode = nil
        cost = nil
    }
    private func checkConnection() -> Bool {
        guard keys.contains(provider) else {
            hasKey = false
            settings = true
            page = .provider
            return false
        }
        return true
    }
    func start() {
        guard ready, !running, checkConnection() else { return }
        id = UUID()
        mode = .continuous
    }
    func press() {
        guard !held else { return }
        held = true
        guard shortcutAvailable, ready, !running, checkConnection() else { return }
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
    func grant(_ permission: Health) {
        if settings && required.contains(permission) { available.insert(permission) }
    }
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
