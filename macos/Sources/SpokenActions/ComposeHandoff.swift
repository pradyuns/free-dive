import AppKit

enum ComposeOutcome: Sendable {
    case stale, unavailable
    // AppKit accepted a request. Presentation and field contents are unverified.
    case requested
}

@MainActor
protocol ComposeService: AnyObject {
    var recipients: [String]? { get set }
    func canPerform(withItems items: [Any]?) -> Bool
    func perform(withItems items: [Any])
}

extension NSSharingService: ComposeService {}

@MainActor
final class ComposeHandoff {
    private let service: (NSSharingService.Name) -> (any ComposeService)?
    private var pending: ComposeDraft?
    // Retain only opaque IDs so replaying a previous review cannot rearm it.
    private var retired = Set<UUID>()

    init(service: @escaping (NSSharingService.Name) -> (any ComposeService)? = { NSSharingService(named: $0) }) {
        self.service = service
    }

    func prepare(_ draft: ComposeDraft) {
        guard !retired.contains(draft.id), pending?.id != draft.id else { return }
        cancel()
        pending = draft
    }

    func cancel() {
        if let pending { retired.insert(pending.id) }
        pending = nil
    }

    // Only the explicit review button calls this. Consume before entering
    // AppKit so a repeated or reentrant approval cannot perform twice.
    func open(_ id: UUID) -> ComposeOutcome {
        guard let draft = pending, draft.id == id else { return .stale }
        cancel()
        let name: NSSharingService.Name = draft.channel == .email ? .composeEmail : .composeMessage
        guard let composer = service(name) else { return .unavailable }
        composer.recipients = [draft.recipient]
        let items: [Any] = [draft.body]
        guard composer.canPerform(withItems: items), composer.recipients == [draft.recipient] else { return .unavailable }
        composer.perform(withItems: items)
        return .requested
    }
}
