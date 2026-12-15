# Free Dive Home and setup

Run `swift run --package-path macos FreeDiveSetupDemo --preview` to try the approved Home design with disposable sample data. This mode never needs an account. Select **Start session**, then **Stop session**, or hold Control–Option–Space for quick use. Scope, mic, permissions, cost, capture and execution are simulated. The demo never submits a model request or posts input. The live overlay belongs to CHA-18.

## Configure the standalone demo

Run `swift run --package-path macos FreeDiveSetupDemo` without the preview flag to start with Provider. This mode writes real Keychain items and opens browser sign-in only when requested. Use a test account for development.

1. Choose ChatGPT for [OpenAI’s open-source sign-in flow](https://developers.openai.com/siwc/token-sharing-open-source/sign-in). It requires an eligible plan with plan usage granted. Alternatively, choose OpenAI API, Anthropic or OpenRouter and save a provider-specific key. Saving a key does not validate it with a provider.
2. Choose optional voice input. Review the intended data sharing and allow simulated permissions once. Mic access appears only for voice. Finish setup to open Home. Reopening starts idle.
3. Start and stop from Home. The quick shortcut is registered only while this demo runs. Releasing it never stops continuous mode. Settings are locked during use.
4. Use Provider to replace or remove a key or disconnect ChatGPT locally. Keychain actions take effect immediately. If a ChatGPT credential disappears from Keychain, sign in again with the same account or confirm **Disconnect saved account** before switching accounts. Removing local credentials does not revoke remote access. Preferences contain provider and voice choices. OAuth host, client and subject identifiers persist locally. Tokens and keys use the demo’s separate Keychain service.

## Verification

Run these commands from the repository root. Only the local check touches Keychain, under a unique test service, and it deletes its temporary item.

```sh
swift run --package-path macos FreeDiveSetupDemo --check
swift run --package-path macos FreeDiveSetupDemo --check-flow
swift run --package-path macos FreeDiveSetupDemo --check-shortcut
swift run --package-path macos FreeDiveSetupDemo --check-local
swift run --package-path macos FreeDiveSetupDemo --screenshots macos/docs/setup
```

The state checks include a disposable RSA signature fixture, nonce and audience checks, and malformed callbacks. The state checks also exercise failed and cancelled saves, stale account recovery, and loopback callbacks on 127.0.0.1 with synthetic data. The local check exercises temporary Keychain storage. The shortcut check uses app-local events and needs the chord to be available. Offscreen renders use synthetic accounts and injected faults.

## Before enabling live sessions

The signed host must check real permissions and capability events, refresh credentials with rotating tokens, revalidate plan access, handle expiry, and establish exactly which media each provider supports. A saved connection alone cannot prove inference access. Confirm the sign-in path with an eligible account before release. Do not reuse the demo credential namespace for a shipping app.

| Condition | Recovery to verify on a signed build |
| --- | --- |
| Screen, Accessibility or microphone access revoked | Restore the relevant permission in Privacy & Security. Reopen if requested and verify access again. |
| Input monitor disabled | Stop input. Check Input Monitoring and verify the event tap is actually running before allowing restart. |
| Provider offline | Check connectivity and configuration. Revalidate the endpoint without sending user content. Check for an uncertain previous effect before retrying. |
| Private step | Let the user finish manually. Require fresh evidence of a safe window and an explicit restart. |

## Live release checklist

- Recheck permissions at launch and before capture. The demo assumes available permissions on relaunch. Verify key release across Spaces, sleep, a lost event tap and keyboard changes. On a lost release or uncertain input state, stop quick capture.
- Replace fixtures with the signed host's window identity and permission observations and Rust capability events. Block unsupported combinations. Show the actual destination and data classes before starting. Keep secrets in the credential store. Never display arbitrary endpoint errors or URLs with credentials.
- On any fault, stop all capture, cancel queued input and pending approvals, and discard old callbacks by session identity. Require all faults to clear and a new explicit start. Verify no old approval can be reused. Only show a cost with current, complete accounting.
- Repeat the flow on a fresh Mac profile, including denials, partial grants, relaunch, simultaneous faults, VoiceOver, keyboard navigation and a provider error containing a fake secret. Inspect logs and UI for the fake secret. Confirm no audio or frames were sent before start or during recovery.

Live integration, accessibility testing and fresh-profile verification remain open for CHA-29 after CHA-26.
