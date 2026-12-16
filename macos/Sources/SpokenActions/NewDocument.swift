import Foundation

enum NewDocument {
    enum Outcome: String { case verified, denied, shared, uncertain }

    static func body(_ request: String, target: PilotTarget, connected: Bool) -> String? {
        let noun: String
        switch target {
        case .notes: noun = "note"
        case .textEdit: noun = "document"
        default: return nil
        }
        var prefixes = ["create a ", "make a ", "create a new ", "make a new ", "new "].flatMap { start in
            [" saying ", " that says ", " with the text "].map { start + noun + $0 }
        }
        prefixes.append("new " + noun + " ")
        if target == .notes || !connected { prefixes.append("draft text ") }
        guard let prefix = prefixes.first(where: { request.lowercased().hasPrefix($0) }) else { return nil }
        let value = String(request.dropFirst(prefix.count))
        return value.trimmingCharacters(in: .whitespaces).isEmpty ? nil : value
    }

    // Only constant code goes on the command line. Compare UTF-8 inside the
    // helper so neither draft nor readback is printed, even on mismatch.
    static func script(_ target: PilotTarget) -> String? {
        let command: String
        switch target {
        case .notes:
            command = """
            tell application id "com.apple.Notes"
                set destinationFolder to get default folder of default account
                if shared of destinationFolder is not false then return "shared"
                set createdItem to make new note at destinationFolder with properties {body:draftBody}
                set didCreate to true
                if createdItem is missing value then return "uncertain"
                set actualText to get plaintext of createdItem
                show createdItem
                activate
            end tell
            """
        case .textEdit:
            command = """
            tell application id "com.apple.TextEdit"
                set createdItem to make new document with properties {text:draftBody}
                set didCreate to true
                if createdItem is missing value then return "uncertain"
                set actualText to get text of createdItem
                activate
            end tell
            """
        default: return nil
        }
        return """
        use framework "Foundation"
        use scripting additions
        set didCreate to false
        try
            set bytesIn to current application's NSFileHandle's fileHandleWithStandardInput()'s readDataToEndOfFile()
            set fields to current application's NSJSONSerialization's JSONObjectWithData:bytesIn options:0 |error|:(missing value)
            set draftBody to (fields's objectAtIndex:0) as text
            set expectedBytes to (fields's objectAtIndex:1)'s dataUsingEncoding:4
            with timeout of 15 seconds
                \(command)
            end timeout
            if actualText is missing value then return "uncertain"
            set actualBytes to (current application's NSString's stringWithString:(actualText as text))'s dataUsingEncoding:4
            if (actualBytes's isEqualToData:expectedBytes) as boolean then return "verified"
        on error number errNumber
            if not didCreate and errNumber is -1743 then return "denied"
        end try
        return "uncertain"
        """
    }

    static func payload(_ text: String, _ target: PilotTarget) -> String {
        guard target == .notes else { return text }
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "<br>")
        return "<div>" + escaped + "</div>"
    }

    static func create(_ target: PilotTarget, _ text: String) async -> Outcome {
        guard let source = script(target), !text.isEmpty, text.utf8.count <= 1024,
              !text.utf8.contains(0), !Task.isCancelled else { return .uncertain }
        return await Task.detached {
            run(source, target, text)
        }.value
    }

    static func run(_ source: String, _ target: PilotTarget, _ text: String,
                    timeout: TimeInterval = 25) -> Outcome {
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            // The bounded request fits in a Darwin pipe before launch. A
            // compile error or early exit therefore cannot cause SIGPIPE.
            let request = try JSONEncoder().encode([payload(text, target), text])
            guard request.count <= 16 * 1024 else { return .uncertain }
            try stdin.fileHandleForWriting.write(contentsOf: request)
            try stdin.fileHandleForWriting.close()
            try process.run()
            // AppleScript timeouts cover individual events only. Never
            // replay make, even if the reply or the helper is lost.
            guard finished.wait(timeout: .now() + timeout) == .success else {
                if process.isRunning { process.terminate() }
                return .uncertain
            }
            guard process.terminationStatus == 0,
                  let data = try stdout.fileHandleForReading.readToEnd(),
                  let value = String(data: data, encoding: .utf8),
                  value.last == "\n",
                  let outcome = Outcome(rawValue: String(value.dropLast())) else { return .uncertain }
            return outcome
        } catch { return .uncertain }
    }
}
