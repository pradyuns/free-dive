# Free Dive Local

This opt-in development app connects typed requests and microphone dictation to the Rust intent monitor and an in-memory sample conversation. It does not read other windows, control other apps, connect to providers, or deliver messages. Only the simulated send changes the sample history. The host, provider settings and benchmark programs remain separate.

Build with `macos/build-pilot` and open `macos/.build/Free Dive Local.app` in Finder. This is a local development bundle without distribution signing. The helper uses the default Rust toolchain architecture. On Apple Silicon use native Rust or an existing compatible Rosetta installation. Speech requires macOS 26, Swift 6.2+ and installed US English dictation. No model download or provider key is required by the app.

## Short walkthrough

1. Choose **Draft to Alice**, then **Run**. Check Alice and “see you soon” appear without an approval or a send.
2. Choose **Speak** and grant microphone access only if you want to try it. Wait for **Listening**. Say “Send a message to Ben saying hello” and click **Finish**. Verify the text and recipient. Approval expires after five seconds. Only **Simulate send** should change the simulated send count. If a permission dialog took focus, click Speak again.
3. Repeat and press Escape or **Stop** during review. Confirm the count stays unchanged. Try Sam, an intentionally ambiguous name. The app should hold and leave any prior draft unchanged.
4. Use **Mark issue** at the first mismatch. **Show log** reveals the current file in Finder and can cancel a pending review by changing focus. Close the window to quit.

Use sample data. Local recognition can mishear words, miss a correction or return a prefix. The grammar supports only the sample patterns. Speech packets are limited to 18 seconds of listening and eight seconds for finalization. Audio received after Finish may be lost. Device delivery, signing, microphone permission on a particular machine and production approval are separate acceptance checks.

## Diagnostics and test coverage

Each launch creates a mode-0600 JSONL file under `~/Library/Logs/FreeDive/Pilot`. Rows contain a schema version, sequence, turn, elapsed milliseconds, event name, revision and simulated send count. Capture failures can include an enumerated audio fault (format, copy, clock, gap, limit, overflow, packet or noAudio). No transcript, contact, message, raw audio, key, or screen content enters these rows. Files remain until deleted. The transcript and sample conversation are visible in memory during the session. The app uses Apple's installed dictation and does not control OS diagnostics.

From the repository root after building, run the bundle checks with direct outbound IP connections denied to the app and its children. The restriction applies to these test commands. It does not constrain separate system services or the ordinary Finder launch.

```sh
app="macos/.build/Free Dive Local.app/Contents/MacOS/FreeDiveLocal"
for check in pilot-window-check pilot-check pilot-audio-check; do
  sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip "*:*"))' "$app" "$check" || exit 1
done
```

The window check runs without showing the window. The controller check exercises correction, cancellation, stale callbacks, duplicate approvals and log privacy. The audio check generates temporary synthetic clips, feeds synthetic Core Media buffers with 0.25 ms timestamp jitter through the capture reader, checks two sample outcomes and rejects missing or repeated buffers. The pilot allows up to 1 ms of clock jitter plus 200 ppm cumulative drift. Sub-millisecond loss can be indistinguishable from jitter. This tolerance is specific to the simulated workflow. It never opens the microphone. Time starts at explicit Finish and ends at local controller readback, excluding speaking, physical device buffering, rendering and approval.
