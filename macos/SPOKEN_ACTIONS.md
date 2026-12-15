# Offline spoken actions experiment (CHA-20)

Run from the repository root on macOS 14+ with Swift 6, a Rust toolchain and the
locked Cargo dependencies already cached. The speech fixtures use the locally
installed Samantha voice. Each command runs independently.

```sh
macos/run-spoken-actions transcript
macos/run-spoken-actions fixtures
macos/run-spoken-actions file
macos/run-spoken-actions paced
cargo test --locked --offline -p fd-safety --all-targets
```

- `transcript` injects the synthetic final utterances. It exercises the downstream
  path without synthesis or Speech permission.
- `fixtures` creates temporary AIFFs with `say -o`, decodes them with AVAudioFile,
  detects the last voiced buffer with FreeDiveMacCore's SpeechEndpointer and
  runs the real-time scheduler against a discard sink. No audio is played.
- `file` gives Apple Speech each entire AIFF as a URL. This measures unpaced
  recognition including Apple's file handling.
- `paced` streams predecoded mono PCM to Apple Speech in approximately 20 ms
  chunks at absolute uptime deadlines, then ends audio at EOF. No microphone
  or playback device is involved.

Both recognition modes require existing Speech authorization and available
en-US on-device support. They set `requiresOnDeviceRecognition` and fail on a
missing prerequisite or recognition error. They never request permission or
substitute the reference transcript. There are no contextual strings or
model hints. No external model or network service participates.

## What the test checks

Each final goes to a persistent fd-safety IntentMonitor over pipes. A small
fixture grammar extracts the recipient and content from “draft/send a message
to … saying …” or accepts “cancel”. Case and punctuation are ignored. This
limits the experiment to controlled commands. Speech can open review only.

The driver looks up unique enabled controls by name in an unattached AppKit
view tree. It invokes target-actions and reads back the conversation header,
editor, history, send count and review state. The test oracle stays outside
recognition and routing. Eight turns cover a draft, replacing a pending send
with a corrected draft, changing threads during review, cancelling another
review while keeping the draft, duplicate Sam buttons and a final simulated
approval. The final turn passes an unposted fixture Tab value to PendingApproval
after 310 ms. Only a simulated decision can append to local history. There is
no window activation, desktop capture, input posting or messaging backend.

## Reading the output

Action runs emit one JSON record per turn and a summary. A mismatch exits
nonzero. Inspect `verified` before treating any time as successful. `wrong`
counts mismatches other than unexpected no-op holds. `withheld` counts explicit
holds including the expected duplicate-name refusal. Cancellation and stale
review have their own outcomes. A recognition error aborts the run.

- `phase` distinguishes the first request from subsequent ones within a process.
  The first can include Rust child startup. No deliberate warmup is performed.
- `decodeMs` measures local AIFF reading, PCM preparation and endpoint analysis.
  Synthesis is outside timing. Only `file` emits `fileRecognitionMs`.
- `paced` reports `speechEndToFinalMs` and `speechEndToVerifiedMs` from the
  scheduled end of the last voiced chunk. These include the AIFF's remaining
  silence and finalization. EOF is known here, so this omits waiting for a
  live silence timeout. `maxLateMs` reports the worst chunk delivery delay.
- `finalToVerifiedMs` covers consuming the final, intent, action and state
  checks. The last turn includes the artificial approval wait.

## Local smoke evidence

On the development Mac, both recognition commands exited 1 with
`SFSpeechRecognizer.authorizationStatus = notDetermined (0). No permission requested.`
**No Apple Speech accuracy or speech-end latency was measured.**

The transcript run returned `turns=8 wrong=0 withheld=1 unexpectedHolds=0 simulatedSends=1`.
One debug run measured 329.23 ms for the first transcript, 0.06–0.30 ms for
the next six and 332.85 ms including simulated approval. The independent
fixture run found voiced endpoints in all eight AIFFs, 0.99–7.79 ms local
decode and 9.09 ms worst scheduling delay. These are single-run smoke results.
