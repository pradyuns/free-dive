Run `./run.sh` on macOS. The checks inject a fake service for every handoff.
They never resolve a real sharing service or open an app.

`ComposeDraft.parse` still returns a clarification for names.
The grammar accepts one ASCII email address or one international number
(+ followed by 8–15 ASCII digits with a nonzero first digit). It checks syntax
only. No account, number, address or identity is looked up. After the first
“ saying ” delimiter, the entire single-line remainder is literal body text,
including additional spaces, quotes and command-like words. Unsupported
controls, blank bodies and requests over 1024 UTF-8 bytes are rejected.

The independent Foundation-only checks exercise `ComposeRecipientRequest.parse`.
It recognizes one or two ASCII words of 2–32 letters each, separated by a
single space, excluding reserved command, address and group words. This is
a syntax check. Two words could be a full name or unrelated words. Never
infer an identity from them. Only `resolving(_:)` with one valid literal
for the original channel creates a fresh draft for review. The command
and separately supplied literal have independent length limits.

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
