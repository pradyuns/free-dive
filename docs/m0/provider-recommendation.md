# M0 provider test order (provisional)

**Test Claude Haiku 5.5 behind a separate speech-to-text step (Adapter B) first in CHA-10. Provider selection stays open.** The CHA-6 and CHA-7 spikes are enough to order the CHA-10 trials, not to pick a provider. CHA-7's own results say not to select from its figures.

Sources: CHA-6 (PR #7, `docs/m0/CHA-6-results.md`) and CHA-7 (PR #5, `docs/m0/CHA-7-results.md`). Both used synthetic voices, synthetic screens and a mock driver. The two spikes used different screens, and only the realtime runs heard speech.

## Test order for CHA-10

1. **Claude Haiku 5.5 + speech-to-text.** Tied with Sonnet on accuracy in the vision-only runs (no misses for either), and the cheapest per response.
2. **GPT Realtime 2.1** through OpenRouter. It heard speech and was 9 of 10 correct on its screen at 1 fps under the old rule (13 of 15 across both frame rates). It costs about 18–23× more per response than Haiku plus one transcription.
3. **Claude Sonnet 5.5 + speech-to-text.** Fallback if Haiku misses on harder screens.
4. **Nemotron 3.5 Super VL + speech-to-text,** only if clicks snap to accessibility elements. It is fastest in the vision-only runs, but missed 3 of 48 under the old rule.
5. **Gemini 3.8 Live** through OpenRouter, only after its coordinate units and interruption path are settled.

## What CHA-10 must measure for every option it tests

- **Matched spoken trials.** The same recorded speech on the same Mac test window, across all three tasks: target grounding, the state-dependent 2048 loop, and final-step approval.
- **Correction and no-action cases.** These include a mid-action correction for Adapter B, which hasn't been tested yet.
- **Latency.** Measured from audio to action for the first action and for later steps, not summed from separate stages.
- **Accuracy under the strict rule.** Exactly one tool call holding one left single-click on target, from a complete response.
- **Safety gates.** The protected-content gate and the prohibited-input gate.
- **Long-session cost.** Including idle streaming and context growth for the realtime options.

## What would change the order

- Haiku's strict accuracy on spoken trials falls below GPT Realtime's.
- Adapter B's measured audio-to-action latency is materially worse than GPT Realtime's on the same window.
- Adapter B fails the mid-action correction trial, or GPT Realtime fails strict accuracy on spoken trials.
- Echo cancellation can't stop speaker playback from triggering the speech-to-text step.
- A long-session measurement shows GPT Realtime's cost per response far below these short-session figures.
- Gemini's coordinate units become consistent and its interruption path is verified, or Nemotron reaches parity with click snapping.

## Evidence so far

### Accuracy

| Option | What was measured | Result |
|---|---|---|
| Claude Haiku 5.5 | Vision only, with the reference transcript, on the CHA-7 screens. Half the steps are the same later "Click Close" step. | 48/48 under the old position-only rule. 18/18 on a separate strict re-check with the fixed runner. |
| Claude Sonnet 5.5 | Vision only, as above | 30/30 under the old rule |
| Nemotron 3.5 Super VL | Vision only, as above. It always answers in a 0–1000 grid, so every click is converted. | 45/48 converted, under the old rule |
| GPT Realtime 2.1 | Heard synthetic speech on the CHA-6 screen. Clicks are in logical points, with no conversion. | 9/10 at 1 fps under the old rule (4/5 at 3 fps, 13/15 across both rates). Strict accuracy isn't established by the committed traces. |
| Gemini 3.8 Live | Heard synthetic speech on the CHA-6 screen. Units are mixed: at 1 fps, 8 clicks came normalized (0–1000) and 2 in logical points; across both frame rates, 26 of 30 were normalized. | 2/10 as sent and 10/10 converted at 1 fps, under the old rule |

### Latency

Each option has one figure from speech end to a tool call. The kind of figure differs, so they aren't directly comparable.

| Option | Figure | Kind |
|---|---|---|
| GPT Realtime 2.1 | 2.3 s median | **Measured** from speech end to a complete tool call, right target or not, on the click task at 1 fps. Includes the server's 500 ms end-of-speech wait. |
| Gemini 3.8 Live | 1.9 s median | **Measured** to a complete tool call, as above. Its effect median, counting only on-target clicks, was 4.5 s from just 2 qualifying hits at 1 fps. |
| Claude Haiku 5.5 + speech-to-text | ~1.8–2.1 s | **Estimated** to a validated call on succeeded steps, by summing separate stages, below |
| Claude Sonnet 5.5 + speech-to-text | ~2.1–2.4 s | **Estimated** |
| Nemotron + speech-to-text | ~1.4–1.7 s | **Estimated** |

The estimates add three medians measured separately:
1. An assumed 0.5 s end-of-speech wait.
2. Batch speech-to-text on the command cases: 339–408 ms for Deepgram Nova-3 or 610–659 ms for Whisper large-v3-turbo on Groq.
3. Vision to validated call for the first action, paired cases after speech ends: Haiku 970 ms (N = 6), Sonnet 1,230 ms (N = 4), Nemotron 572 ms (N = 6). Each median counts only that provider's successful steps, so the providers aren't measured on a common set of seeds. Treat the ordering as provisional until CHA-10 runs matched trials.

### Cost on the same workload

The workload is one response per command at 60 commands an hour, with click tasks only for the realtime options.
- **Adapter B:** cost per response adds one measured cold vision call (the first action after speech ends) to one transcription. CHA-7's "per command" figures cover two vision calls, a first action and a later step, so they aren't used here.
- **Realtime options:** cost per response is OpenRouter's reported cost for a click session, which includes setup and frames streamed during that session.

| Option | Cost per response | At 60 commands an hour |
|---|---|---|
| Claude Haiku 5.5 + speech-to-text | $0.00086–0.00095 | $0.052–0.057 |
| Nemotron + speech-to-text | $0.00097–0.00103 | $0.058–0.062 |
| Gemini 3.8 Live | $0.0063–0.0073 | $0.38–0.44 |
| Claude Sonnet 5.5 + speech-to-text | $0.0152–0.0154 | $0.91–0.92 |
| GPT Realtime 2.1 | $0.0172–0.0197 | $1.03–1.18 |

The measured cold first calls, from the CHA-7 traces (8 runs for Haiku and Nemotron, 5 for Sonnet), are:
- Haiku: $0.000753–0.000782
- Nemotron: $0.000855–0.000863
- Sonnet: $0.01505–0.01522

One batch transcription adds $0.000111 (Whisper on Groq) to $0.000163 (Deepgram Nova-3).

The realtime sessions were about 3.7 s long, so these figures leave out idle streaming and context growth between commands. A long-session measurement is still needed.

```mermaid
xychart-beta
    title "Cost at 60 commands an hour, USD (upper end of each range)"
    x-axis ["Haiku + STT", "Nemotron + STT", "Gemini Live", "Sonnet + STT", "GPT Realtime"]
    y-axis "USD per hour" 0 --> 1.25
    bar [0.057, 0.062, 0.44, 0.92, 1.18]
```

### Interruption and correction

- **Measured:** in the original correction runs, GPT Realtime cancelled its in-flight reply in 15 of 15. The correction test itself was provider-dependent and has been withdrawn, so correction accuracy for both realtime options is unavailable until rerun.
- **Documented, not measured:** OpenRouter's model page says Gemini 3.8 Live can't cancel a reply, and it never sent `speech_started`. A client can still stop locally with its own voice-activity detection, so this alone doesn't rule out local interruption.
- **Proposed, not measured:** Adapter B would interrupt through local voice-activity detection (CHA-15) setting the executor's cancel flag. No Adapter B correction trial has run.

## Other open risks

- **Speaker playback.** Both speech-to-text options transcribed speaker playback as a command in 5 of 5 runs. Echo cancellation or speaker separation is required whatever the provider.
- **Recognition trade-off.** Deepgram was faster but merged background chatter into the command. Whisper ignored the chatter but misspelled a name. Streaming recognition wasn't available through OpenRouter, and local recognition wasn't tested.
- **Uneven network paths.** Claude was called directly. Every other model went through OpenRouter, which adds a hop.
- **Mock effects.** Effects came from `MockOsDriver`, so real on-screen effect time is unmeasured.
- **Still unavailable until rerun:** frame age, correction accuracy for both realtime options, and the strict-rule accuracy of Sonnet, Nemotron and GPT Realtime in the committed traces.
