# Setup and recovery demo

Run `swift run --package-path macos FreeDiveSetupDemo`. This separate developer executable uses synthetic windows, permissions, provider profiles and cost events. It never reads the screen, microphone, credentials or permission database, opens a provider connection or injects input. Cove and Reef are fictional. The demo has no pending action queue.

## Reproduce the flow

1. Choose Mail or Notes. Start with voice off. Compare the typed disclosure with voice enabled on each provider. Cove receives audio and Reef receives a transcript in the simulated flow. Review which images would leave the Mac.
2. Continue and simulate access. Microphone access should only appear for voice. Granting access must leave capture off. Select Start new session.
3. Check the app and microphone indicators. Cost starts unavailable. Use the Demo events menu to inject a sample cumulative cost in USD. Stop with Escape or Stop session and confirm the cost clears.
4. Start again and use the Demo events menu for each recovery condition below. Confirm capture and microphone turn off immediately. Simulate recovery. Check that you must explicitly start a new session. Back to settings must let you change the scope and provider.

| Condition | Recovery to verify on a signed build |
| --- | --- |
| Screen, Accessibility or microphone access revoked | Restore the relevant permission in Privacy & Security. Reopen if requested and verify access again. |
| Input monitor disabled | Stop input. Check Input Monitoring and verify the event tap is actually running before allowing restart. |
| Provider offline | Check connectivity and configuration. Revalidate the endpoint without sending user content. Check for an uncertain previous effect before retrying. |
| Private step | Let the user finish manually. Require fresh evidence of a safe window and an explicit restart. |

Run `swift run --package-path macos FreeDiveSetupDemo --check` for the state checks. Regenerate the offscreen review images with `swift run --package-path macos FreeDiveSetupDemo --screenshots macos/docs/setup` on a Mac with a window server.

## Live release checklist

- Replace fixtures with the signed host's window identity and permission observations and Rust capability events. Block unsupported combinations. Show the actual destination and data classes before starting. Keep secrets in the credential store. Never display arbitrary endpoint errors or URLs with credentials.
- On any fault, stop all capture, cancel queued input and pending approvals, and discard old callbacks by session identity. Require all faults to clear and a new explicit start. Verify no old approval can be reused. Only show a cost with current, complete accounting.
- Repeat the flow on a fresh Mac profile, including denials, partial grants, relaunch, simultaneous faults, VoiceOver, keyboard navigation and a provider error containing a fake secret. Inspect logs and UI for the fake secret. Confirm no audio or frames were sent before start or during recovery.

Live integration, accessibility testing and fresh-profile verification remain open for CHA-29 after CHA-26.
