# M0 provider recommendation (provisional)

**Recommendation: Claude Haiku 5.5 for vision and tool calls, behind a separate speech-to-text step (Adapter B).** Keep Claude Sonnet 5.5 as the fallback for harder screens.

This is input for the CHA-10 go/no-go, not the decision itself. It combines two live spikes: CHA-6 (PR #7, `docs/m0/CHA-6-results.md`) and CHA-7 (PR #5, `docs/m0/CHA-7-results.md`). Those used synthetic voices, synthetic screens and a mock driver. CHA-10 still needs real speech on the Mac test window from CHA-3.

## Options compared

| Option | Correct clicks | Speech end → validated action | Cost | Verdict |
|---|---|---|---|---|
| **Claude Haiku 5.5** + speech-to-text | **48/48** | ~1.8–2.1 s, estimated | ~$0.0017 per command | **Recommended** |
| Claude Sonnet 5.5 + speech-to-text | 30/30 | ~2.1–2.4 s, estimated | ~$0.030 per command | Fallback for harder screens |
| GPT Realtime 2.1 (OpenRouter) | 9/10 | 2.3 s median, measured | $12–22 per session hour | Runner-up |
| Nemotron 3.5 Super VL + speech-to-text (OpenRouter, Together) | 45/48 | ~1.4–1.7 s, estimated | ~$0.0019 per command | Fastest, misses too often |
| Gemini 3.8 Live (OpenRouter) | 2/10 as sent; 10/10 read as thousandths | 1.9 s median, measured | $6–10 per session hour | Not usable through OpenRouter |

```mermaid
xychart-beta
    title "Speech end to validated action, ms (median; Adapter B rows estimated, upper end)"
    x-axis ["Nemotron + STT", "Haiku + STT", "Gemini Live", "Sonnet + STT", "GPT Realtime"]
    y-axis "ms" 0 --> 2600
    bar [1690, 2130, 1879, 2430, 2333]
```

### How the numbers were built

- **Realtime rows (CHA-6)** are measured from the end of speech to the complete tool call: the median for the click task at 1 frame per second, N = 10. They already include the server's 500 ms end-of-speech silence wait.
- **Adapter B rows (CHA-7)** add three medians measured separately:
  - A 0.5 s end-of-speech wait. This is assumed, to match the realtime runs; CHA-7 didn't measure it.
  - Batch speech-to-text on the command cases: Deepgram Nova-3 at 339–408 ms or Whisper large-v3-turbo on Groq at 610–659 ms.
  - Vision to validated call for the first action after speech ends: Haiku 970 ms, Sonnet 1272 ms, Nemotron 528 ms.
- **Correct clicks** count every first-action and later step: 8 trials × 3 conditions × 2 steps for Haiku and Nemotron, and 5 × 3 × 2 for Sonnet. Realtime rows count the 10 click runs.
- **Costs per command** add the cold vision request ($0.0015 Haiku, $0.0302 Sonnet, $0.0017 Nemotron) and one transcription ($0.0001–0.0002). Realtime costs are OpenRouter's reported session cost divided by session time. Sessions are short and mostly idle while frames stream.

## Why Haiku

- **Accuracy first.** It hit every target. A tool that clicks on someone's computer can't trade misses for a few hundred milliseconds.
- **Latency is competitive.** The estimated 1.8–2.1 s matches or beats GPT Realtime's measured 2.3 s, which also pays for the OpenRouter hop.
- **Cost scales per command, not per open session.** At 60 commands an hour, Haiku costs about $0.10 an hour, against $12–22 an hour for a GPT Realtime session and $6–10 for Gemini Live.
- **Speech-onset prefill doesn't help yet.** Warming the cache saved about 40 ms on the first action and cost 23–26% more per command (CHA-7). Leave it off.

## Why not the others

- **Gemini 3.8 Live through OpenRouter.** It can't cancel a reply and never sends `speech_started`. In 15 of 15 correction runs, the wrong command's tool call was complete before the correction began, so a live system would have executed it. It also answers in a 0–1000 coordinate grid whatever the prompt says. Context compression and session resumption aren't exposed through OpenRouter.
- **Nemotron 3.5 Super VL.** It's fastest, but it missed 3 of 48 targets: two multi-step bursts and one click just outside a button. It also needs its 0–1000 coordinates rescaled, and it reported no cache hits. Revisit it if clicks snap to accessibility elements.
- **GPT Realtime 2.1.** It follows the declared coordinates, and it handles barge-in best: it cancelled its first reply in 15 of 15 corrections. But it's slower and far more expensive per hour. Adapter B can get the same stop behavior from local voice-activity detection (CHA-15).

## Risks to resolve before CHA-10

- **Speaker playback.** Both speech-to-text options transcribed speaker playback as a command in 5 of 5 runs. Echo cancellation or speaker separation is required whatever the model.
- **Recognition trade-off.** Deepgram was faster but merged background chatter into the command. Whisper ignored the chatter but misspelled a name ("Raman" as "Rahman"). Streaming recognition wasn't available through OpenRouter, and local recognition wasn't tested.
- **Small and synthetic samples.** N is 5–10 per condition, voices come from macOS `say`, and the screens are synthetic. Treat p95 values as exploratory.
- **Not one end-to-end run.** The Adapter B rows add up separately measured stages. CHA-10 should time the whole pipeline in one run.
- **Uneven network paths.** Claude was called directly. Every other model went through OpenRouter, which adds a hop.
- **Mock effects.** Effects came from `MockOsDriver`, so the real on-screen effect time is still unmeasured.
