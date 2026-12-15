# Setup and recovery demo

Run `swift run --package-path macos FreeDiveSetupDemo`. This separate developer executable uses synthetic windows, permissions, provider profiles and cost events. It never reads the screen, microphone, credentials or permission database, opens a provider connection or injects input. Cove and Reef are fictional. The demo has no pending action queue.

## Reproduce the flow

1. On first launch choose a provider and optionally enable voice. Simulate access once. The demo saves the provider and voice preference in local defaults. Relaunch to verify the controls open idle. Change preferences in Settings while stopped.
2. Hold Control–Option–Space from another app. Release to stop quick use. The demo registers this chord while running and indicates a conflict if registration fails. Click Start for continuous use. Press and release the chord again and check that continuous use stays on. Stop with the on-screen button or Escape with the window focused.
3. The demo uses Mail as the eligible foreground fixture. Try Demo events → Switch app for Notes. No window picker or provider prompt appears. Check microphone state and sample cost. No cost should appear before an accounting event.
4. Use Demo events for each interruption below. Check capture and microphone turn off immediately. Simulate recovery and verify the controls remain idle until a fresh hold or Start.

| Condition | Recovery to verify on a signed build |
| --- | --- |
| Screen, Accessibility or microphone access revoked | Restore the relevant permission in Privacy & Security. Reopen if requested and verify access again. |
| Input monitor disabled | Stop input. Check Input Monitoring and verify the event tap is actually running before allowing restart. |
| Provider offline | Check connectivity and configuration. Revalidate the endpoint without sending user content. Check for an uncertain previous effect before retrying. |
| Private step | Let the user finish manually. Require fresh evidence of a safe window and an explicit restart. |

Run `swift run --package-path macos FreeDiveSetupDemo --check` for the state checks. Run `swift run --package-path macos FreeDiveSetupDemo --check-shortcut` on a Mac to briefly register the chord and exercise press and release using app-local Carbon notifications. No system keystrokes are posted. Regenerate the offscreen review images with `swift run --package-path macos FreeDiveSetupDemo --screenshots macos/docs/setup` on a Mac with a window server.

## Live release checklist

- Recheck permissions at launch and before capture. The demo assumes available permissions on relaunch. Verify key release across Spaces, sleep, a lost event tap and keyboard changes. On a lost release or uncertain input state, stop quick capture.
- Replace fixtures with the signed host's window identity and permission observations and Rust capability events. Block unsupported combinations. Show the actual destination and data classes before starting. Keep secrets in the credential store. Never display arbitrary endpoint errors or URLs with credentials.
- On any fault, stop all capture, cancel queued input and pending approvals, and discard old callbacks by session identity. Require all faults to clear and a new explicit start. Verify no old approval can be reused. Only show a cost with current, complete accounting.
- Repeat the flow on a fresh Mac profile, including denials, partial grants, relaunch, simultaneous faults, VoiceOver, keyboard navigation and a provider error containing a fake secret. Inspect logs and UI for the fake secret. Confirm no audio or frames were sent before start or during recovery.

Live integration, accessibility testing and fresh-profile verification remain open for CHA-29 after CHA-26.
