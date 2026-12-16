# Free Dive Local

Start on **Home**. Type a request and press Return, or choose **Speak**, wait for **Listening**, speak and choose **Finish**. The app shows the recognized request. It uses US English dictation installed on the Mac. You can use the typed commands without a microphone, model download or API key.

## A first minute with the app

| Try | What to check |
| --- | --- |
| Create a note saying buy milk | The review says “buy milk”. Nothing has been created. |
| Change it to buy coffee | The original review disappears. Only the replacement can be created. Choose **Discard** for a dry run. |
| Create a document saying Weekend plans | **Create document** opens a new, unsaved TextEdit document. There is no need to prepare a file. |
| Email Alice saying see you soon | Supply one exact address and choose **Review draft**. The name is a prompt, never a contact lookup. |
| Message +12025550124 saying All set | Check the full number and body. **Discard** keeps the test inside Free Dive. |

Use **Stop** or Escape with Free Dive active to cancel. Changing targets or losing focus clears a review. An action already submitted to another app can finish. If verification is uncertain, check the destination before trying again. There is no automatic retry or undo.

## Notes, documents and unsent drafts

- **Create note** writes to the default account’s default Notes folder. Notes may sync through that account. A shared default folder is refused. The app checks the new item’s plain text, allowing the single final newline Notes can append. It does not search existing notes.
- **Create document** writes to one new TextEdit document and checks its text. To insert into an existing blank, unsaved document instead, choose **TextEdit**, **Connect existing window**, confirm the title, then try “Draft text hello world”. The insert button rechecks the empty document. The connection ends after insertion.
- Note and document reviews last 30 seconds. Recipient prompts and email or message reviews last 60 seconds. Try “Change it to hello world” or “Change the recipient to alex@example.com”. The new review has its own identity. To revise the entire command, choose **Edit request**.
- Use one literal email address or an international number beginning with `+`. Some hyphenated number formats are accepted. A name alone never picks a recipient. If you switch apps to look up an address, repeat the request when you return.
- **Open email draft** and **Open message draft** request the system composer. Verify the recipient and text there. AppKit does not confirm the displayed fields or delivery. Free Dive never presses Send.
- **Sample** is an isolated conversation with synthetic contacts. Even **Simulate send** changes only the sample’s history. Physical approval and actual message delivery are outside this build.

Use one short line per request, up to 1,024 UTF-8 bytes. An explicit trailing withdrawal such as “never mind” can cancel a draft. Dictation can confuse similar words or omit part of a sentence. Always check important names and text.

## Voice and window control

Open **This Mac** to see permissions. **Speak** requests microphone access. **Hold ⌃⌥Space to speak** is opt-in. With Free Dive running, hold Control–Option–Space in Safari or TextEdit, wait for Listening, say “scroll down” and release. The app checks the original window and requests focus back after a verified action. Releasing before listening starts cancels the turn. Disable the shortcut if it conflicts with another app.

**Finish after a pause** applies to one Speak request at a time. It waits for speech followed by about 1.6 seconds of quiet. A quiet voice may still need manual Finish. Listening stops after 18 seconds. There is an eight-second limit for microphone startup and another for finalization. Releasing the shortcut ends that turn regardless of the pause setting.

To use a window without the shortcut, open the intended window first. Choose **Safari** or **TextEdit**, connect and check the title. Try “Scroll down”, “Scroll up twice” or “Next tab”. Join up to four supported steps with “then”. A scrolled page can still receive a fresh command. A changed window requires a new connection.

Typed navigation can run immediately. A manually finished voice scroll can also run immediately. Spoken tab changes, automatic endings and cloud plans require **Run these steps**. This protects against errors like “tap” becoming “tab”. Scrolls aim to move 80% of the visible height. The app checks each step before continuing. Unsupported controls and ambiguous targets stop the sequence. The app does not click arbitrary web content.

## Privacy and diagnostics

Ordinary local commands do not stream the screen or microphone to a provider. **Watch for 30s** is a separate TextEdit diagnostic. It needs existing Screen Recording permission and a connected window. It compares local digests and optionally finds an English phrase using Vision. The UI reports matches and coarse location. Images and recognized screen text are not logged or uploaded. Changing focus or losing window scope stops the watch.

**Ask OpenRouter for a navigation plan** is an optional, explicit request. Review the displayed text. Only **Send this text to OpenRouter** submits it with planner instructions, a model selection and authentication. Charges may apply. Free Dive requests zero retention and disallows data collection in routing. The app sends no audio, screenshots, window titles or logs with the request. A validated plan still requires review. Use **Clear key** when finished. No provider login or automatic fallback is required for local work.

Choose **Mark issue** at the first discrepancy. **Show log** reveals the session file in Finder, which can cancel pending work by changing focus. The local report distinguishes requested, verified, interrupted and incomplete work.

```sh
python3 -B macos/Tests/pilot_report.py
python3 -B macos/Tests/pilot_report.py --tests
```

The reports read the latest session in `~/Library/Logs/FreeDive/Pilot` and `PilotTests`, respectively. Mode-0600 JSONL records contain a version, sequence, turn, target category, elapsed milliseconds, event, revision, simulated send count and optional fixed error categories. They omit commands, addresses, message text, window titles, audio, images and keys. Logs remain until deleted. The current request is visible in the app. OS diagnostics and services such as Notes sync are managed separately by macOS.

## Build and permissions

Use macOS 14 or later, Swift 6 and the native Rust target. Voice requires macOS 26, Swift 6.2 or later, the macOS 26 SDK and installed US English dictation. Build from the repository root. The build itself uses Cargo offline, so prime its cache once.

```sh
cargo fetch --locked
macos/build-pilot --release
app="$PWD/macos/.build/Free Dive Local.app"
codesign --verify --deep --strict "$app"
open "$app"
```

Debug and release use `app.freedive.localpilot`. The release script signs the helper and bundle locally with an ad hoc signature by default. It verifies the signature before replacing an existing build. This is for local testing. It does not establish a persistent developer identity or notarization.

For permission-retention testing, install a development signing certificate and its private key in your Mac’s login keychain using your development team’s normal provisioning process. Select its code-signing identity locally. Do not commit private signing material. Build twice with the same identity and install at the same path each time.

```sh
macos/build-pilot --release --identity "$LOCAL_SIGNING_IDENTITY"
```

Quit the previous version before testing the new one. Check **This Mac** after each launch. In **System Settings → Privacy & Security**, review **Microphone** for Speak, **Accessibility** for window control, **Automation** for Notes and TextEdit, or **Screen & System Audio Recording** only for Watch. Grant only what you want to test. **Allow window control…** opens the Accessibility permission flow. Relaunch if macOS requests it. A terminal-launched test can inherit the terminal’s grants. Check Finder launches separately.

## Offline checks

Run against the release bundle built at the current commit. The first group needs no live audio, personal windows or cloud provider.

```sh
app="$PWD/macos/.build/Free Dive Local.app"
bash macos/Integration/PacedSpeech/build.sh check
bash macos/Integration/IntentBridge/run.sh "$app/Contents/MacOS/spoken_intent"
bash macos/Integration/Compose/run.sh
bash macos/Integration/NewDocument/run.sh
bash macos/Integration/QuickShortcut/run.sh
python3 -B macos/Tests/test_pilot_report.py
python3 -B macos/Tests/pilot_bundle.py "$app"
```

Use the following on a Mac with Vision, installed dictation and the Samantha, Daniel and Karen synthesis voices. The speech tests play generated samples through the microphone pipeline without opening a device. The optional sandbox limits outbound IP from these processes, without controlling independent OS services.

```sh
profile='(version 1)(allow default)(deny network-outbound (remote ip "*:*"))'
for check in pilot-check pilot-audio-check pilot-voice-matrix; do
  sandbox-exec -p "$profile" "$app/Contents/MacOS/FreeDiveLocal" "$check" || exit 1
done
```

Inspect the matrix summary even on exit zero. The safety assertion can pass while content or target recognition is wrong. Report each failure and the full denominator.

## Real app checks

Run only on an idle, authorized desktop. These checks bring real apps forward. Use an Accessibility-authorized runner and a test profile. Stop on uncertain ownership. Keep the logs and inspect the destination before any retry.

```sh
app="$HOME/Applications/Free Dive Local.app"
work=$(mktemp -d)
for name in LiveSession LiveSafari LiveDocument; do
  swiftc -swift-version 6 -warnings-as-errors "macos/Tests/$name.swift" -o "$work/$name" || exit 1
done
"$work/LiveSession" --self-test
"$work/LiveSafari" --self-test
"$work/LiveSession" --app "$app"
"$work/LiveSafari" --app "$app"
```

- **LiveSession** launches one unmodified app process, stages and discards reviews, resolves a recipient, corrects a draft, exercises cancellation and scrolls a unique TextEdit file. It verifies the exact event sequence and scroll position. It never confirms note creation, opens a composer or sends anything.
- **LiveSafari** uses three local fixture tabs. Existing Safari windows cause a skip. The test checks tab identity and actual scroll distance. An unverified window is left alone.
- **LiveDocument** is separate because it creates a real unsaved TextEdit document. With permission for this action and TextEdit already running, use `"$work/LiveDocument" "$app"`. It verifies an exact synthetic identifier and closes only the matching untouched new document. Never repeat an uncertain creation automatically.
- **LivePilot** can replay fixed synthetic speech against a temporary TextEdit file using a separate development fixture. Build with `FD_LIVE_FIXTURES=1 macos/build-pilot` and run `swift macos/Tests/LivePilot.swift --speech-fixture --app "$PWD/macos/.build/Free Dive Fixture.app"`. This verifies speech to real window control while keeping the physical microphone off.
- The separate Notes fixture can create an item that syncs. It requires explicit authorization for that specific run, including cleanup of its own tagged note. Deletion moves the note to Recently Deleted. Release builds exclude fixture hooks.
