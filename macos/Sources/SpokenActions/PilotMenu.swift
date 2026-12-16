import AppKit

@MainActor
enum PilotMenu {
    static func make() -> NSMenu {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }

        // Leave targets nil so AppKit routes commands to the current first responder.
        let app = submenu("Free Dive Local")
        app.addItem(withTitle: "Hide Free Dive Local", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
                    keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Free Dive Local", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu("File")
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = submenu("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        return bar
    }

    // Check the detached menu without dispatching actions or asking editors to validate Paste.
    static func check(_ bar: NSMenu) {
        func commands(_ index: Int, _ title: String, _ expected: [(String, String, NSEvent.ModifierFlags)]) {
            let menu = bar.item(at: index)?.submenu
            precondition(menu?.title == title && menu?.autoenablesItems == true)
            let items = menu!.items.filter { !$0.isSeparatorItem }
            precondition(items.count == expected.count)
            for (item, (action, key, modifiers)) in zip(items, expected) {
                precondition(item.target == nil && item.action == NSSelectorFromString(action))
                precondition(item.keyEquivalent == key)
                precondition(key.isEmpty || item.keyEquivalentModifierMask == modifiers)
            }
        }
        precondition(bar.numberOfItems == 4)
        commands(0, "Free Dive Local", [
            ("hide:", "h", .command), ("hideOtherApplications:", "h", [.command, .option]),
            ("unhideAllApplications:", "", []), ("terminate:", "q", .command)
        ])
        commands(1, "File", [("performClose:", "w", .command)])
        commands(2, "Edit", [
            ("undo:", "z", .command), ("redo:", "z", [.command, .shift]),
            ("cut:", "x", .command), ("copy:", "c", .command),
            ("paste:", "v", .command), ("selectAll:", "a", .command)
        ])
        commands(3, "Window", [("performMiniaturize:", "m", .command)])
    }
}
