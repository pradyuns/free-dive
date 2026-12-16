Run `./run.sh` on macOS. The checks inject a fake service for every handoff.
They never resolve a real sharing service or open an app.

Use `ComposeDraft.parse` locally. A clarification is terminal for that request.
The grammar accepts one ASCII email address or one international number
(+ followed by 8–15 ASCII digits with a nonzero first digit). It checks syntax
only. No account, number, address or identity is looked up. After the first
“ saying ” delimiter, the entire single-line remainder is literal body text,
including additional spaces, quotes and command-like words. Unsupported
controls, blank bodies and requests over 1024 UTF-8 bytes are rejected.

Keep one main-actor handoff per pilot. Prepare only for review. Cancel on
invalidation and prepare a fresh draft when editing. Capture the reviewed ID
in the explicit open action. A matching attempt consumes the pending slot,
including when unavailable. Cancellation cannot recall a submitted request.

The installed Messages scripting dictionary has no draft creation command.
AppKit's compose services accept a recipient array and plain text separately.
No sms: or mailto: URL is constructed. A requested result means only that
perform(withItems:) was called. The OS may decline asynchronously or alter
fields. Ask the user to inspect the native composer. Never claim opened,
saved, verified, or sent. Native app account and sync behavior is outside
the pilot's control.
