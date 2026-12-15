# Offline spoken actions experiment (CHA-20)

Run from the repository root on macOS 14+ with Swift 6, a Rust toolchain and the
locked Cargo dependencies already cached. The speech fixtures use the locally
installed Samantha voice. Each command runs independently.

```sh
macos/run-spoken-actions dictation
macos/run-spoken-actions transcript
macos/run-spoken-actions fixtures
macos/run-spoken-actions file
macos/run-spoken-actions paced
cargo test --locked --offline -p fd-safety --all-targets
```

- `dictation` requires macOS 26+, Swift 6.2+ with the macOS 26 SDK and the
  installed en-US dictation model. It uses SpeechPackets with SpeechAnalyzer
  and DictationTranscriber. No hints, downloads, microphone or permission
  requests. Only the synthetic audio goes to the transcriber.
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

The legacy `file` and `paced` modes require existing Speech authorization and available
en-US on-device support. They set `requiresOnDeviceRecognition` and fail on a
missing prerequisite or recognition error. They never request permission or
substitute the reference transcript. There are no contextual strings or
model hints. No external model or network service participates.

## What the test checks

Each final goes to a persistent fd-safety IntentMonitor over pipes. A small
fixture grammar extracts the recipient and content from “draft/send a message
to … saying …” or accepts “cancel”. Command matching ignores case and punctuation. The body after the first explicit “ saying ” separator keeps its original case, punctuation, and spacing. Repeated separators and blank bodies are withheld. This
limits the experiment to controlled commands. Speech can open review only.

The driver looks up unique enabled controls by name in an unattached AppKit
view tree. It invokes target-actions and reads back the conversation header,
editor, history, send count and review state. The test oracle stays outside
recognition and routing. Ten turns cover a draft, replacing a pending send
with a corrected draft, changing threads during review, cancelling another
review while keeping the draft, duplicate Sam buttons, an absent
recipient, tentative speech and a final simulated approval. The last turn
waits 310 ms, revalidates the staged state and consumes a fixture decision
from PendingApproval. It checks time and revision without exercising gesture
handling. No input events, window activation, capture or messaging backend.

## Reading the output

Action runs emit one JSON record per turn and a summary. A mismatch exits
nonzero. Inspect `verified` before treating any time as successful. `wrong`
counts mismatches other than unexpected no-op holds. `withheld` counts explicit
holds including the expected duplicate-name refusal. Cancellation and stale
review have their own outcomes. `exactIntent` requires both normalized word
equality and the expected Rust scope. Verification also requires the expected
outcome and UI readback. Dictation errors invalidate pending approval, count
as failures and skip dispatch. Subsequent checks retain the actual UI state,
so one failure may affect later checks. Legacy speech errors abort the run.

- `phase` distinguishes the first request from subsequent ones within a process.
  The first can include Rust child startup. No deliberate warmup is performed.
- `dictation` uses mono 16 kHz Int16 WAVs. As in PacedSpeech, prepend 200 ms
  silence, trim after the last sample with magnitude above 330, pad to a
  20 ms packet boundary and add 140 ms silence. Deliver 320 samples per
  absolute uptime deadline. Both speech-end metrics start at the scheduled
  end of the last above-threshold sample and include padding, tail, explicit
  release and finalization. This is a known synthetic endpoint.
- `decodeMs` measures local file reading, PCM preparation and endpoint analysis.
  Synthesis is outside timing. Only `file` emits `fileRecognitionMs`.
- `paced` reports `speechEndToFinalMs` and `speechEndToVerifiedMs` from the
  scheduled end of the last voiced chunk. These include the AIFF's remaining
  silence and finalization. EOF is known here, so this omits waiting for a
  live silence timeout. `maxLateMs` reports the worst chunk delivery delay.
- `finalToVerifiedMs` covers consuming the final, intent, action and state
  checks. The last turn includes the artificial approval wait.

## Local smoke evidence

The legacy modes previously returned `notDetermined` and remain gated.
The transcript control verified all ten turns. The Rust bridge test passed
offline. The following timings are for dictation only, on macOS 26.4.1 with
an arm64 debug build. First means first in process, with no guarantee of
cold OS caches. Synthesis and decoding precede the measurement.

Before the payload and approval fixes, two process runs verified 20/20 outcomes with exact normalized words and
Rust scope, zero recognition errors, zero wrong actions and zero unexpected
holds. Each run withheld all three negative commands, rejected the changed
thread and recorded one simulated send. Speech end to verified outcome in ms:

| Run | First draft | Next eight median (range) | Final including 310 ms wait | Worst packet lateness |
| --- | ---: | ---: | ---: | ---: |
| 1 | 190.6 | 172.7 (157.2–188.3) | 503.7 | 19.4 |
| 2 | 170.9 | 174.2 (163.7–176.5) | 500.1 | 12.2 |

The second run measured 176.5 ms for the corrected draft and 172.8 ms for
cancel. These are repeated fixtures with one voice and a constrained grammar.
They do not measure live endpoint detection, noisy speech, human approval
time, physical gesture validation or delivery to another application.

## Payload fidelity

The transcript check separately stages a draft containing a mixed-case ID,
a time and a decimal price. It also changes punctuation during a simulated
review without changing the thread or revision. The old ticket must be
rejected. The earlier fixture silently rewrote “3:30” as “3 30” and “$5.25”
as “5 25”. The driver now reads the body from the original transcript.

Normalized words alone cannot establish message fidelity. The UI readback
also has to match the expected body exactly. Even exact staging cannot fix
a recognition error. In a separate development run with the Eddy voice,
“lunch today” became “loves today” and the verified score fell to 9/10.
That draft stayed unsent. The Samantha run passed 10/10. Both runs used
the same ten synthetic commands and the known audio boundary.

## Concurrent approval checks

The transcript suite also starts a simulated approval for Ben and replaces
the review with Alice's while the first wait is pending. That waiter must
return stale, leave the replacement available for separate review and send
nothing. Cancelling an approval task disarms its own review. Intervening
speech invalidates the previous review. Two waiters on one ticket can
produce only one simulated send. These isolated controls use their own
conversation and are excluded from the ten scored turns.

The fixture still treats the recognized words as the proposed content.
Command words in a body can cause a hold. A recognition error that survives
review can lead to a wrong simulated send, which the separate history check
scores as a failure. No synthetic approval represents human consent.

With both fixes in place, a Samantha dictation rerun verified 10/10 turns.
First draft took 169 ms, the next eight took a median 174 ms and the final
simulated send took 499 ms including the 310 ms wait.

## Immediate padding experiment

Run `macos/run-spoken-actions flush` and compare with `macos/run-spoken-actions dictation`.
Both pace every source packet through the packet containing the last voiced
sample. The experimental mode then delivers all seven synthetic silence
packets immediately, preserving the recognizer's audio timeline. It relies
on the fixture's known end and cannot decide when someone has finished talking.

On one arm64 rerun after the approval fix, both modes verified 10/10 Samantha
turns. First draft took 79 vs 181 ms, median of the next eight took 48 vs
179 ms, and the simulated final send took 394 vs 514 ms including 310 ms
of approval delay (flush vs paced). Total post-speech waits were 853 and
2108 ms. The paired target test in Integration/PacedSpeech also checks
confusing names. Three false activations per arm remain. A separate Eddy
run still misheard “lunch today” as “loves today” in a draft, scoring 9/10.
These are local synthetic tests with detached controls. The experiment
does not change hands-free timing or enable live dispatch.
