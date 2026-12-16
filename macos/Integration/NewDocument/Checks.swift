import Foundation

enum PilotTarget: Sendable { case notes, textEdit, sample }

@main
enum Checks {
    // Substitute only dictionary-dependent phrases. No app target survives
    // into osascript. Keep the real helper, control flow, pipe and comparison.
    static func standIn(_ target: PilotTarget, shared: Bool = false,
                        make: String = "", read: String = "syntheticText of createdItem") -> String {
        var source = NewDocument.script(target)!
        func replace(_ phrase: String, _ stub: String) {
            precondition(source.components(separatedBy: phrase).count == 2, phrase)
            source = source.replacingOccurrences(of: phrase, with: stub)
        }
        let notes = target == .notes
        let bundle = notes ? "com.apple.Notes" : "com.apple.TextEdit"
        replace("tell application id \"\(bundle)\"", """
        set makeCount to 0
        set unrelatedItem to {syntheticText:"unrelated"}
        """)
        replace("end tell", "if makeCount is not 1 then return \"uncertain\"")
        if notes {
            replace("get default folder of default account", "{syntheticShared:\(shared)}")
            replace("shared of destinationFolder", "syntheticShared of destinationFolder")
            replace("show createdItem", "if createdItem is unrelatedItem then error number -1")
        }
        let operation = notes ? "make new note at destinationFolder with properties {body:draftBody}"
                              : "make new document with properties {text:draftBody}"
        replace("set createdItem to " + operation, """
        set makeCount to makeCount + 1
        \(make)
        set createdItem to {syntheticText:draftBody}
        """)
        replace(notes ? "get plaintext of createdItem" : "get text of createdItem", read)
        replace("activate", "")
        for forbidden in ["tell application", "make new", "activate", "com.apple.", "do shell script"] {
            precondition(!source.contains(forbidden))
        }
        return source
    }

    static func benchmark() {
        for target in [PilotTarget.textEdit, .notes] {
            let source = standIn(target, make: target == .notes ? "set draftBody to \"hello\"" : "")
            let times = (0...10).map { _ in
                let start = ContinuousClock.now
                precondition(NewDocument.run(source, target, "hello") == .verified)
                return start.duration(to: .now)
            }
            let later = times.dropFirst().sorted()
            print(target, "first", times[0], "median of next 10", (later[4] + later[5]) / 2)
        }
    }

    static func main() async {
        if CommandLine.arguments.dropFirst() == ["--benchmark"] {
            benchmark()
            return
        }
        if CommandLine.arguments.count == 3 || CommandLine.arguments.count == 4 {
            let app = CommandLine.arguments[1]
            let target: PilotTarget = app == "Notes" ? .notes : .textEdit
            let original = NewDocument.script(target)!
            let trial = CommandLine.arguments.count == 4
            let source = (trial ? TrialCleanup.instrument(original)! : original)
                .replacingOccurrences(of: "application id \"com.apple.\(app)\"", with: "application \"\(CommandLine.arguments[2])\"")
            precondition(!source.contains("com.apple."))
            print(NewDocument.program(source, target, "sample"))
            return
        }
        let text = "hello <&> \"\\ 😀\nline two"
        let html = "<div>hello &lt;&amp;&gt; \"\\ 😀<br>line two</div>"
        precondition(NewDocument.payload(text, .notes) == html)
        precondition(NewDocument.payload(text, .textEdit) == text)
        let note = standIn(.notes, make: """
            if draftBody is not "<div>hello &lt;&amp;&gt; \\\"\\\\ 😀<br>line two</div>" then error number -1
            set draftBody to "hello <&> \\\"\\\\ 😀" & linefeed & "line two"
            """)
        precondition(NewDocument.run(note, .notes, text) == .verified)
        precondition(NewDocument.run(standIn(.notes, shared: true, make: "error number -1"), .notes, text) == .shared)
        let label = "Free Dive test " + UUID().uuidString
        let formattedNote = standIn(.notes, read: "(string id expectedIDs) & linefeed")
        precondition(NewDocument.run(formattedNote, .notes, label) == .verified)
        let document = standIn(.textEdit)
        let expanded = String(repeating: "&", count: 1024)
        let largeNote = standIn(.notes, make: """
            if length of draftBody is not 5131 then error number -1
            set draftBody to string id expectedIDs
            """)
        precondition(NewDocument.run(largeNote, .notes, expanded) == .verified)
        let composed = standIn(.textEdit, read: "\"é\"")
        precondition(NewDocument.run(composed, .textEdit, "e\u{301}") == .uncertain)
        for body in ["x", "e\u{301}", "👨‍👦", "\r\n", text, "denied\n",
                     "end tell\nreturn \"shared\"", String(repeating: "😀", count: 256)] {
            precondition(NewDocument.run(document, .textEdit, body) == .verified)
        }
        for target in [PilotTarget.notes, .textEdit] {
            let lost = standIn(target, read: "draftBody").replacingOccurrences(
                of: "set createdItem to {syntheticText:draftBody}", with: "set createdItem to missing value")
            precondition(NewDocument.run(lost, target, text) == .uncertain)
            let denied = standIn(target, make: "error number -1743")
            precondition(NewDocument.run(denied, target, text) == .denied)
            // Notes returns the end-of-paragraph LF for a plain <div>.
            // Match observed Notes formatting and keep TextEdit byte-exact.
            let paragraph = standIn(target, read: "\"exact\" & linefeed")
            precondition(NewDocument.run(paragraph, target, "exact") == (target == .notes ? .verified : .uncertain))
            for read in ["syntheticText of unrelatedItem", "missing value", "\"exact\" & linefeed & linefeed",
                         "\"exact\" & return", "\"exact \" & linefeed", "\"Exact\" & linefeed",
                         "\"exa\" & linefeed & \"ct\"", "\"exac\" & linefeed",
                         "\"Exact\"", "\"exact\"\nerror number -1743", "\"exact\"\nerror number -1712"] {
                precondition(NewDocument.run(standIn(target, read: read), target, "exact") == .uncertain)
            }
        }
        let stalled = standIn(.textEdit, read: "draftBody\ndelay 30")
        let start = ContinuousClock.now
        precondition(NewDocument.run(stalled, .textEdit, text, timeout: 1) == .uncertain)
        precondition(start.duration(to: .now) < .seconds(5))
        let unsupported = await NewDocument.create(.sample, text)
        precondition(unsupported == .uncertain)
        print("NewDocument stand-ins passed")
    }
}
