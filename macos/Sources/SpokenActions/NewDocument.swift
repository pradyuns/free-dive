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
        var starts = ["create a ", "make a ", "write a ", "create a new ", "make a new ", "new "]
        if target == .notes { starts.append("take a ") }
        var prefixes = starts.flatMap { start in
            [" saying ", " that says ", " with the text "].map { start + noun + $0 }
        }
        prefixes.append("new " + noun + " ")
        if target == .notes || !connected { prefixes.append("draft text ") }
        let source = request as NSString
        let lower = request.lowercased() as NSString
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }),
              source.substring(to: prefix.utf16.count).utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let value = source.substring(from: prefix.utf16.count)
        return value.trimmingCharacters(in: .whitespaces).isEmpty ? nil : value
    }

    // AppleScript text equality folds case and normalization. For valid
    // Unicode, matching scalar sequences is equivalent to matching UTF-8.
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
        // Notes may include a single paragraph terminator in plaintext
        // for the outer <div>. No trimming, folding or matching prefixes.
        let paragraph = target == .notes
            ? "if actualIDs is (expectedIDs & {10}) then return \"verified\""
            : ""
        return """
        set didCreate to false
        try
            with timeout of 15 seconds
                \(command)
            end timeout
            if actualText is missing value then return "uncertain"
            set actualIDs to ((id of (actualText as text)) as list)
            if actualIDs is expectedIDs then return "verified"
            \(paragraph)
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

    static func program(_ source: String, _ target: PilotTarget, _ text: String) -> String {
        // Only decimal integers and commas can enter the script from
        // either string. Send the entire script through private stdin.
        func ids(_ value: String) -> String {
            value.unicodeScalars.map { String($0.value) }.joined(separator: ",")
        }
        return """
        set draftBody to string id {\(ids(payload(text, target)))}
        set expectedIDs to {\(ids(text))}
        \(source)
        """
    }

    static func run(_ source: String, _ target: PilotTarget, _ text: String,
                    timeout: TimeInterval = 25) -> Outcome {
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            let request = Data(program(source, target, text).utf8)
            guard request.count <= 32 * 1024 else { return .uncertain }
            // Escaped Notes bodies can exceed one pipe buffer. Keep the
            // deadline active during writes, including early helper exits.
            let writer = stdin.fileHandleForWriting
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { return .uncertain }
            try process.run()
            DispatchQueue.global().async {
                defer { try? writer.close() }
                try? writer.write(contentsOf: request)
            }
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
