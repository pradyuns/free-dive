#if FD_LIVE_FIXTURES
import Foundation

enum TrialCleanup {
    static func instrument(_ script: String) -> String? {
        let marker = "if actualText is missing value then return \"uncertain\""
        guard script.components(separatedBy: marker).count == 2 else { return nil }
        return script.replacingOccurrences(of: marker, with: marker + "\n" + noteCleanup)
    }

    // No searching by name or "first item". The reference never leaves this
    // request. Abort if the content, destination or sharing state has changed.
    private static let noteCleanup = """
    with timeout of 10 seconds
        tell application id "com.apple.Notes"
            set fixtureID to get id of createdItem
            if shared of destinationFolder is not false then return "uncertain"
            if shared of createdItem is not false then return "uncertain"
            if password protected of createdItem is not false then return "uncertain"
            if (count attachments of createdItem) is not 0 then return "uncertain"
            set matchingNotes to get every note of destinationFolder whose id is fixtureID
            if (count of matchingNotes) is not 1 then return "uncertain"
            set freshText to get plaintext of createdItem
        end tell
        set freshIDs to ((id of (freshText as text)) as list)
        if freshIDs is not expectedIDs and freshIDs is not (expectedIDs & {10}) then return "uncertain"
        if freshIDs is not ((id of (actualText as text)) as list) then return "uncertain"
        tell application id "com.apple.Notes"
            if id of createdItem is not fixtureID then return "uncertain"
            delete createdItem
            repeat 10 times
                set remainingMatches to get every note of destinationFolder whose id is fixtureID
                if (count remainingMatches) is 0 then exit repeat
                delay 0.15
            end repeat
            if (count remainingMatches) is not 0 then return "uncertain"
        end tell
    end timeout
    """
}
#endif
