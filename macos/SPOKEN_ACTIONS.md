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

## Hands-free endpoint comparison

Run these independently with the same prerequisites as `dictation`. Each starts
a fresh process, runs the full suite and exits nonzero on **any** failure. Run
both even if the first fails. Expect failures from the shorter setting.

```sh
macos/run-spoken-actions endpoint1000
macos/run-spoken-actions endpoint500
```

The listener receives one 320-sample packet every 20 ms at absolute deadlines.
It sends the packet to SpeechPackets, computes RMS on those same samples, then
queries the production SpeechEndpointer on the packet clock. `endpoint500`
adds a stop after 500 ms since the detector's last voiced packet. Both retain
the original onset, adaptive floor, 8 s no-speech timeout and 20 s limit.
No-speech cancels recognition. A hard cap after onset fails closed. Neither
listener gets a length, EOF indication, hints, source words or reference
timing. Silence or seeded room noise continues indefinitely on demand.

Fixtures use Samantha at 16 kHz. Trim each fragment to the first and last
samples exceeding 330 in magnitude, prepend 200 ms silence once and splice
fragments with 200 through 900 ms of zeros in 100 ms steps. At each gap test
both a split draft and a complete send request followed by a body correction
(even hundreds) or negation (odd hundreds). Unchanged controls include a draft
and send request. Other cases cover duplicate Sam contacts, spoken cancellation
mid-request, a manual editor change at packet 30, and deterministic uniform
noise from −128 to 127 PCM units under speech and alone.

Each case has a fresh unattached conversation. Only finalized segments reach
the Rust bridge, shared message parser and unique AppKit control lookup.
The result is a **read-only proposal**. A changed revision or ambiguous target
withholds it. There is no staging, approval ticket or send in these modes.
This measures proposal verification, excluding dispatch and human approval.
A correction should withhold the original proposal. The harness does not try
to rewrite the message from the correction.

Score the first endpoint against the full fixture. `falseEnd` means the cut
precedes the last reference speech sample, even if finalization takes long
enough for the missing suffix to have been spoken. A later recovery cannot
erase the failure. `lostIntent` counts failures of normalized words or scope,
including recognition errors. Verification also checks the proposed recipient
and body, or required absence of a proposal, and unchanged UI apart from the
injected edit. `failedProposals` counts proposals on unverified turns.
`holds` counts all absent proposals, including noise, errors
and cancellation. `unexpectedHolds` counts missing requested proposals.
These counts overlap.

Match `turn` and `voiceSHA256` across runs to check that the reference PCM
before noise injection is identical. The digest is taken after scoring.
`stopMs` is elapsed packet time. Latencies start at the scheduled end of the
last above-threshold sample before adding noise. Final latency may be negative
on a false end. Only verified speech has `speechEndToVerifiedMs`. Noise alone
has no speech reference. Compare first requests separately and use the same
verified later cases for both medians to avoid rewarding dropped turns.

### Local result on macOS 26.4.1, arm64 debug

**Keep the original timeout.** The 500 ms experiment lost nine intents.
Five split drafts at 500–900 ms stopped after “Draft a message to Alice”.
Four complete prefixes at 600–900 ms proposed reviewing “lunch tomorrow”
without hearing “actually lunch today” or “do not send it”. All nine produced
recognizer finals. No application action or approval occurred.

| Silence | Verified | False ends | Lost intent | Holds | Unexpected holds | Failed proposals | Recognition errors |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 ms | 23/23 | 0 | 0 | 12 | 0 | 0 | 0 |
| 500 ms | 14/23 | 9 | 9 | 13 | 5 | 4 | 0 |

The detected end of a voiced packet can differ from the last above-threshold
sample. The 500 ms negation survived while the 500 ms split draft failed.
Both policies cancelled the noise-only case at 8 s.

The table pairs the 500 ms run with a subsequent baseline run. All 23
reference digests matched. An earlier baseline also verified 23/23.
Times in ms start at reference speech end. Later medians use only the 12
later speech fixtures verified by both. The first request is process-first
with no guarantee of cold OS caches.

| Silence | First final | First verified | Later final | Later verified (range) | Worst packet lateness |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1,000 ms | 1,035.0 | 1,035.5 | 1,025.8 | 1,026.1 (970.5–1,039.0) | 24.2 |
| 500 ms | 529.2 | 529.8 | 522.2 | 522.5 (469.1–537.8) | 32.5 |

This small synthetic suite uses one voice, spliced pauses and low-level
stationary noise. It cannot establish safe live behavior or characterize
other voices, room conditions or overlapping speakers.

## Opt-in hands-free preview

Run `macos/run-spoken-actions adaptive` on the same offline setup. It runs
the original 23 cases in order, followed by six controls. They cover negation
after 260, 340 and 940 ms, negation over noise after 760 ms, a split draft
at 940 ms, and two successive 700 ms pauses separating a send request,
“Actually lunch today” and “Do not send it”.

The original stream continues through the 1,000 ms gate. At 160 ms of
detected quiet, a second local recognizer starts decoding a snapshot of
**all** packets so far. Its text is eligible for the read-only preview
model on the first quiet packet at or after 260 ms with a result available.
Starting the copy at 280 ms in a pilot left too little time for decoding.
The first resumed voiced packet clears the model and cancels any pending
decode before publication. A cancelled task cannot publish into a later
pause. Subsequent snapshots include the correction. This costs another
decode per qualifying pause and retains up to 20 seconds of PCM in memory.

Only the independent original stream feeds the existing final-only
proposal checks. A correction can invalidate a send without supplying
a new routable message. No preview is promoted, even if its words match
the final. A complete request and the same request followed by a delayed
veto are indistinguishable until speech resumes. We found no reliable
earlier gate for a subset here. Pauses beyond the original gate remain a
risk.

Each JSON `previews` entry records text and elapsed `readyMs`, with
`retractedMs` on resumed speech. `superseded` counts attempts dropped before
display on resumption. `speechEndToPreviewMs` and `previewExact` score the
last unretracted preview against the full reference, separately from
final verification. The run fails on a missing, stale or incorrect last
preview or a preview on noise. This measures display model availability.
There is no rendered UI, human perception measurement, approval or dispatch.

### Local adaptive result, arm64 debug

**Expect a nonzero exit on this setup.** The 940 ms split draft stopped at
2,500 ms after “Draft a message to Alice”, before the body. The last voiced
packet ended at 1,500 ms. The RMS detector can count quiet speech edges as
part of the pause. Both the preview and final missed the suffix. There was
one unexpected hold and no incorrect proposal. The 940 ms veto survived.
The twice-revised request retracted both earlier previews, ended in “Do not
send it” and produced no proposal. The pilot and retained run matched on all
29 PCM hashes, stop times and proposal decisions.

| Cases | Verified | Exact last preview / speech | Published | Retracted | Superseded before display |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original | 23/23 | 22/22 | 38 | 16 | 1 |
| Additional | 5/6 | 5/6 | 11 | 5 | 1 |

All 21 retracted texts matched prefixes of the normalized final transcripts.
They were incomplete. Noise alone produced no preview. Neither recognizer
reported errors. Worst packet lateness was 71.9 ms.

Times in ms from reference speech end, using verified speech only.
The failed draft is excluded from timing and counted above.

| Cases | Preview ready | Independent final | Verified proposal or hold |
| --- | ---: | ---: | ---: |
| First draft | 293.2 | 1,033.9 | 1,034.6 |
| Original later median (21) | 290.5 | 1,021.9 | 1,022.1 |
| Additional median (5) | 252.1 | 970.8 | 970.9 |

On the 22 original speech turns, preview readiness ranged from 247.3 to
384.8 ms, with a median of 290.8 ms. The median paired lead over verification
was 727.6 ms. Starting decoding earlier increased retractions from 13 to 16
on those turns compared with the pilot. This is a feedback gain only.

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
