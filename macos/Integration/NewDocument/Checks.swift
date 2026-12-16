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

    static func main() async {
        if CommandLine.arguments.count == 3 {
            let app = CommandLine.arguments[1]
            let source = NewDocument.script(app == "Notes" ? .notes : .textEdit)!
                .replacingOccurrences(of: "application id \"com.apple.\(app)\"", with: "application \"\(CommandLine.arguments[2])\"")
            precondition(!source.contains("com.apple."))
            print(source)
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
        let document = standIn(.textEdit)
        for body in [text, "denied\n", "end tell\nreturn \"shared\"", String(repeating: "😀", count: 256)] {
            precondition(NewDocument.run(document, .textEdit, body) == .verified)
        }
        for target in [PilotTarget.notes, .textEdit] {
            let lost = standIn(target, read: "draftBody").replacingOccurrences(
                of: "set createdItem to {syntheticText:draftBody}", with: "set createdItem to missing value")
            precondition(NewDocument.run(lost, target, text) == .uncertain)
            let denied = standIn(target, make: "error number -1743")
            precondition(NewDocument.run(denied, target, text) == .denied)
            for read in ["syntheticText of unrelatedItem", "missing value", "\"exact\" & linefeed",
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
