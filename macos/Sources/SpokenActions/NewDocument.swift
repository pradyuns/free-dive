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

    // Only constant code goes on the command line. Draft text travels down a private pipe.
    static let input = """
    use framework "Foundation"
    use scripting additions
    set bytesIn to current application's NSFileHandle's fileHandleWithStandardInput()'s readDataToEndOfFile()
    set draftBody to (current application's NSString's alloc()'s initWithData:bytesIn encoding:4) as text

    """
    static func script(_ target: PilotTarget) -> String? {
        let command: String
        switch target {
        case .notes:
            command = """
            tell application id "com.apple.Notes"
                set destinationFolder to default folder of default account
                if shared of destinationFolder is not false then return "shared"
                set createdNote to make new note at destinationFolder with properties {body:draftBody}
                set readback to plaintext of createdNote
                show createdNote
                activate
                return "ok:" & readback
            end tell
            """
        case .textEdit:
            command = """
            tell application id "com.apple.TextEdit"
                set createdDocument to make new document with properties {text:draftBody}
                set readback to text of createdDocument as text
                activate
                return "ok:" & readback
            end tell
            """
        default: return nil
        }
        return input + """
        try
            with timeout of 15 seconds
                \(command)
            end timeout
        on error number errNumber
            if errNumber is -1743 then return "denied"
            return "uncertain"
        end try
        """
    }

    static func payload(_ text: String, _ target: PilotTarget) -> String {
        guard target == .notes else { return text }
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return "<div>" + escaped + "</div>"
    }

    static func create(_ target: PilotTarget, _ text: String) async -> Outcome {
        guard let source = script(target), !text.isEmpty, text.utf8.count <= 1024 else { return .uncertain }
        return await Task.detached {
            let process = Process(), stdin = Pipe(), stdout = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                defer { try? stdin.fileHandleForWriting.close() }
                try stdin.fileHandleForWriting.write(contentsOf: Data(payload(text, target).utf8))
                try stdin.fileHandleForWriting.close()
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0, let value = String(data: data, encoding: .utf8)
                else { return .uncertain }
                let result = value.trimmingCharacters(in: .newlines)
                if result == "denied" { return .denied }
                if result == "shared" { return .shared }
                return result.utf8.elementsEqual(("ok:" + text).utf8) ? .verified : .uncertain
            } catch { return .uncertain }
        }.value
    }
}
