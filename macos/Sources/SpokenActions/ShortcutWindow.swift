import AppKit

/// The source of an explicit shortcut press. A missing surface means a
/// different app invoked the shortcut but cannot supply a safe window.
/// This is distinct from pressing the shortcut in Free Dive itself.
@MainActor
struct ShortcutWindow {
    let kind: PilotTarget?
    let surface: (any DesktopSurface)?
    let restore: @MainActor () -> Void
    var stillFrontmost: @MainActor () -> Bool = { true }

    static func frontmost() -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return Self(kind: nil, surface: nil, restore: {})
        }
        guard app.processIdentifier != getpid() else { return nil }
        let kind = [PilotTarget.safari, .textEdit].first { $0.bundle == app.bundleIdentifier }
        let attached = kind.map { MacSurface(pid: app.processIdentifier, kind: $0) }
        return Self(kind: kind, surface: attached, restore: {
            guard !app.isTerminated, NSApp.isActive else { return }
            app.activate()
        }, stillFrontmost: {
            !app.isTerminated && NSWorkspace.shared.frontmostApplication == app
        })
    }

    // Pin the actual AX main window before Free Dive activates. Read no
    // document text, title, control tree or screen pixels at this point.
    func pinned() async throws -> Self {
        guard stillFrontmost() else { throw DesktopError.changed }
        if let mac = surface as? MacSurface {
            do { try await mac.pin() }
            catch {
                guard stillFrontmost() else { throw DesktopError.changed }
                // Dictation for drafts still works without window access.
                return Self(kind: kind, surface: nil, restore: {}, stillFrontmost: stillFrontmost)
            }
        }
        guard stillFrontmost() else { throw DesktopError.changed }
        return self
    }
}
