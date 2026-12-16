# Free Dive Local

The development app starts in **Sample**. Typed requests and on-device dictation go through the Rust intent monitor. Sample sends are simulated. The **Notes** and **TextEdit** tabs can create real content after confirmation. TextEdit and Safari can also control an existing window after you connect. No mode delivers messages.

Build with `macos/build-pilot` and open `macos/.build/Free Dive Local.app` in Finder. This is a local development bundle without distribution signing. The helper uses the default Rust toolchain architecture. On Apple Silicon use native Rust or an existing compatible Rosetta installation. Speech requires macOS 26, Swift 6.2+ and installed US English dictation. No model download or provider key is required by the app.

## Sample walkthrough

1. Choose **Draft to Alice**, then **Run**. Check Alice and “see you soon” appear without an approval or a send.
2. Choose **Speak** and grant microphone access only if you want to try it. Wait for **Listening**. Say “Send a message to Ben saying hello” and click **Finish**. Verify the text and recipient. Approval expires after five seconds. Only **Simulate send** should change the simulated send count. If a permission dialog took focus, click Speak again.
3. Repeat and press Escape or **Stop** during review. Confirm the count stays unchanged. Try Sam, an intentionally ambiguous name. The app should hold and leave any prior draft unchanged.
4. Use **Mark issue** at the first mismatch. **Show log** reveals the current file in Finder and can cancel a pending review by changing focus. Close the window to quit.

Use sample data. Local recognition can mishear words, miss a correction or return a prefix. The grammar supports only the sample patterns. Speech packets are limited to 18 seconds of listening and eight seconds for finalization. Audio received after Finish may be lost. Device delivery, signing, microphone permission on a particular machine and production approval are separate acceptance checks.

## Create something without connecting

Choose **Notes**, click Speak, say “Create a note saying pick up coffee” and click Finish. Review the exact text and click **Create note** within 30 seconds. The app asks Notes to create a new note in the default account’s default folder and checks the new note’s plain text. Shared default folders are refused. Notes may sync through your account. Free Dive does not search existing notes.

Choose **TextEdit** and try “Create a document saying hello world”. **Create document** opens a new unsaved document. When disconnected, “Draft text hello world” also creates a new document after confirmation. Connect first only to insert into an existing blank document.

macOS may request Automation access after confirmation. No Accessibility or Screen Recording permission is needed for creation. Stop or switch targets before confirming to discard the draft. Once confirmed, creation may finish even if you stop. If verification fails, check the app before trying again. There is no automatic retry. The bundle checks simulate the creation destination and never write to your Notes or TextEdit.

## Try a real window

1. Open a new empty, unsaved TextEdit document. Keep it visible. In Free Dive choose **TextEdit** and **Connect**. Accessibility access is required for app control. If needed, grant it manually in System Settings and reconnect. Check the displayed main window title and capabilities. Disconnect if the window is wrong.
2. Type “Draft text hello world” and click **Run**. Check the document stays empty. Review the text and choose **Insert into empty TextEdit document** within 30 seconds. This changes the real document. Free Dive checks the editor again and reads back the inserted text. Check the document before retrying any unverified change. There is no automatic retry or undo.
3. For navigation, connect a long TextEdit document with a vertical scrollbar or a Safari window with native tabs. Try “scroll down” or “next tab”. Join up to four steps with “then”. Typed navigation runs immediately. **Finish** can scroll immediately. Spoken tab changes require **Run these steps** because dictation can confuse “tap” and “tab”. Each step needs fresh control state and verified readback. Unsupported or ambiguous controls stop the sequence. Web content is excluded.
4. **Stop**, Escape or losing focus cancels pending work. An action already submitted to macOS can still take effect. Reconnect if the target changes.

**Watch for 30s** is a separate TextEdit diagnostic requiring existing Screen Recording permission. It compares local image digests from the connected window while Free Dive has focus. It does not save images or feed a planner. Ordinary commands do not require screen capture.

**Ask OpenRouter** is optional. Only pressing **Send this text to OpenRouter** submits the displayed request with navigation instructions, model choice and authentication. The preview falls back to the last request if the field is empty. Charges may apply. The app requests zero retention and disables provider data collection. It sends no audio, images, window titles or logs. A suggestion cannot act until you choose **Run these steps**. Use **Clear key** when done. Live provider compatibility and real app accessibility controls need separate testing.

## Diagnostics and test coverage

Run `python3 -B macos/Tests/pilot_report.py` to summarize the latest session. It prints fixed event descriptions, timing and issue markers. A request without verified readback stays unconfirmed.

Each launch creates a mode-0600 JSONL file under `~/Library/Logs/FreeDive/Pilot`. Rows contain a schema version, selected target app category, sequence, turn, elapsed milliseconds, event name, revision and simulated send count. Desktop failures include a fixed error category. Capture failures can include an enumerated audio fault (format, copy, clock, gap, limit, overflow, packet or noAudio). No transcript, contact, message, raw audio, key, or screen content enters these rows. Files remain until deleted. The transcript and sample conversation are visible in memory during the session. The app uses Apple's installed dictation and does not control OS diagnostics.

From the repository root after building, run the bundle checks with direct outbound IP connections denied to the app and its children. The restriction applies to these test commands. It does not constrain separate system services or the ordinary Finder launch.

```sh
app="macos/.build/Free Dive Local.app/Contents/MacOS/FreeDiveLocal"
for check in pilot-window-check pilot-check pilot-audio-check; do
  sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip "*:*"))' "$app" "$check" || exit 1
done
```

The window check runs without showing the window. The controller check exercises correction, cancellation, stale callbacks, duplicate approvals and log privacy. The audio check generates temporary synthetic clips, feeds synthetic Core Media buffers with 0.25 ms timestamp jitter through the capture reader, checks two sample outcomes and a simulated desktop scroll and rejects missing or repeated buffers. The pilot allows up to 1 ms of clock jitter plus 200 ppm cumulative drift. Sub-millisecond loss can be indistinguishable from jitter. The synthetic test never opens the microphone. Time starts at explicit Finish and ends at local controller readback, excluding speaking, physical device buffering, rendering and approval.

## Live UI regression test

Run `swift macos/Tests/LivePilot.swift` on a Mac with the updated pilot installed under ~/Applications and an Accessibility-authorized runner. This opt-in test brings real windows forward. Leave the controls alone while it runs. It starts a separate pilot process, tests sample cancellation and Notes and TextEdit previews, then scrolls a unique temporary file in TextEdit down and back. It checks the file URL and scrollbar position independently, closes the fixture on a clean run and terminates only its own pilot. If the window changes, the fixture may be left open. Test logs go to ~/Library/Logs/FreeDive/PilotTests. It never approves creation, opens the microphone or submits cloud requests. Accessibility access inherited from the runner does not establish permission for a Finder launch.
