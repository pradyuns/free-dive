# CHA-7: transcription and speech-onset prefill results

Live run on 2026-12-14 from one Mac on a home network. The original run's live spend was **$0.60**, including probes, and its traces account for $0.581 of it. The strict re-check below cost another $0.015. The cap was $5.

Raw traces are in `crates/fd-daemon/fixtures/live/`. They hold timings, token counts and costs only. The original trials are `cha7-*.jsonl`. The strict re-check is in `recheck/`, outside that glob, so the two are never pooled. If both are passed, `prefill report` refuses them, in either order and even inside one file. It tells them apart by run ID: the fixed runner prefixes every run ID with a batch ID, and the original runner did not. After the CHA-7 review, every figure below was re-scored offline from these traces with the fixed report code. No paid or live calls were made for the re-score. To reproduce every table below, from the original trials only:

```sh
cargo run -p fd-daemon -- prefill report crates/fd-daemon/fixtures/live/cha7-*.jsonl
```

> **Don't use these figures for provider selection yet.** The review found that the runner credited some invalid clicks and could lose or misprice failed calls. The runner is fixed, but the committed traces predate the fix. Some checks can be redone from the traces and some can't; see [What the committed traces can re-check](#what-the-committed-traces-can-re-check). Figures marked **unavailable until rerun** need a new paid run with the fixed runner.

## Strict re-check: Haiku 5.5 (fixed runner)

After the review fixes, one small paid run re-checked the figure the provider recommendation depends on: Haiku's click accuracy under the fixed rule. The rule requires exactly one tool call holding one left single-click on target, and terminal completion evidence. The run used `prefill vision 3 anthropic:claude-haiku-5-5`, so 3 trials in each of the 3 conditions, 18 steps. It cost $0.015, and its trace is `crates/fd-daemon/fixtures/live/recheck/cha7-vision-haiku-strict-recheck.jsonl`.

```sh
cargo run -p fd-daemon -- prefill report crates/fd-daemon/fixtures/live/recheck/cha7-vision-haiku-strict-recheck.jsonl
```

- **Accuracy:** 18 of 18 steps passed the fixed rule, 6 of 6 in each condition, including the stale stress case.
- **Completion and cost:** every call had terminal completion and a known cost. No `invalid_tool_call` or `incomplete_response` occurred.
- **Prefill readiness:** both paired warm-ups were ready before their completion was sent (`prefix_ready: true`, 0 overlapped), and both were cache hits. The stale warm-up was rejected as designed.
- **Latency:** first-action validated-call medians were 967 ms post-speech, 896 ms with local preparation and 858 ms with prefill. At N = 2 these medians are noise, not a ranking. They come from this trace alone and are not part of the tables below.
- **Later runner fixes:** after this run, the runner was tightened three more ways. A stop or finish reason now counts only if the response finished normally, the budget is checked again before the later step, and a transcription reply needs a `text` field. None changes this trace. Every completion's output was 110–159 tokens, under the 1,024-token limit, every call had a known cost, and the run made no transcription calls.

Sonnet and Nemotron weren't re-run, so their accuracy under the fixed rule is still **unavailable until rerun**.

## Summary

- **Prefill caching works, but it did not shorten the first action in the paired cases.** With Anthropic, the warm-up cached the whole prefix (tools, system prompt and frame, about 6,970 tokens). In the paired cases, every completion read it back: 6 of 6 for Haiku and 4 of 4 for Sonnet. Median time to first token was 639 ms with prefill against 680 ms cold for Haiku, and 754 ms against 700 ms for Sonnet. These gaps are within noise at N = 4–6: Nemotron, which never hit the cache, showed a 62 ms gap in prefill's favour, from N = 6 post-speech against N = 5 prefill. Prefill added 16% (Haiku) and 14% (Sonnet) to the cost of each paired command. The traces don't record when each warm-up returned, so we can't tell whether a completion overlapped its warm-up. Whether any warm-up was ready when its completion was sent is **unavailable until rerun**. For now, don't enable paid prefill for the first action at this prefix size, but treat that as provisional.
- **Moving base64 encoding before speech end saves nothing we can measure.** The local-preparation arm moved only one piece of work ahead of speech end: base64 encoding of an existing in-memory PNG. It captured nothing and drew no new pixels. In the paired cases, its medians differed from post-speech upload in both directions: -36, +72 and -46 ms to first token for Haiku, Sonnet and Nemotron. Nemotron's gap compares N = 5 local preparation against N = 6 post-speech. That is network noise. The trace doesn't timestamp the encode on its own. This conclusion covers base64 encoding of an existing PNG only. Real screen capture and encoding are still to be measured.
- **The low-latency endpoint is faster, and its click accuracy is unavailable until rerun.** Nemotron 3.5 Super VL on Together, through OpenRouter, returned a validated call in a median 572 ms after post-speech upload in the paired cases (N = 6). Haiku took 970 ms (N = 6) and Sonnet 1,230 ms (N = 4). Nemotron's paired first-action N is 6 post-speech, 5 local preparation and 5 prefill. Each arm's median comes from that arm's own successful steps, not from a common set of seeds, so don't rank Nemotron's arms against each other. Nemotron cost about 13% more per command than Haiku. Under the old rule, which checked only the click position, Nemotron put 45 of 48 clicks on target, against 48 of 48 for Haiku and 30 of 30 for Sonnet. The fixed rule also requires exactly one tool call and a left single-click. The traces don't record mouse button, click count or extra tool calls, so accuracy under the fixed rule is **unavailable until rerun**. Nemotron answers in a 0–1000 grid, so its clicks must be rescaled. It reported no cache hits.
- **Speech-to-text:** OpenRouter offers no streaming transcription, so only batch requests were measured. Deepgram Nova-3 was fastest, with a median of 0.34–0.43 s, but it transcribed the background chatter as part of the command. Whisper large-v3-turbo on Groq ignored the chatter but took about 0.6 s and misspelled the name. Both recognizers transcribed speaker playback every time, which would cause a false interruption. Local recognition was not run.

## What the committed traces can re-check

| Review rule | Re-checkable from the traces? | Result |
|---|---|---|
| A step counts only after terminal completion evidence | Indirectly. All 78 Anthropic completions carry a final output-token count of 109–170. That count arrives only in `message_delta`, which also carries the stop reason. All 56 OpenRouter calls carry final usage and cost, which arrive after the finish reason. The traces don't record the reason itself, but every completion's output (109–170 Anthropic, 74–112 OpenRouter tokens) is under the 1,024-token limit, so none stopped at `max_tokens` or `length`. | Holds for every call. No published figure changes. |
| A failed call is kept, with unknown cost if final usage is missing | Yes. Every one of the 126 vision steps has exactly one completion usage event, and every run has both steps. All 50 STT calls have a usage event and a transcript, so no reply lacked `text`. No usage event has a null cost. | No call was lost. Spend figures stand. |
| Exactly one tool call, holding one left single-click | No. The traces record only the action kind `click`, not the button or click count. The old parser dropped any extra tool calls before the trace was written. | Click accuracy under the fixed rule is **unavailable until rerun**. Latency samples come from steps that passed the old position-only rule. A step the fixed rule rejects would drop out. |
| Warm-up start, completion and readiness at send | Partly. `prefill_sent` marks the start. The traces have no `prefill_done` or `prefix_ready`. | Overlap is **unavailable until rerun**, and the report prints it as `overlapped=unknown`. Cache reads show the prefix was cached by the time each completion was processed, not whether the warm-up had returned before the completion was sent. |
| The stale case is the same task in every arm | No. In the committed run, only the prefill arm saw the moved list. The other arms ran the name case on the unchanged frame. | The stale stratum is reported per arm. Comparing arms on the stale case is **unavailable until rerun**. The fixed runner moves the list in every arm. |
| Unique run IDs per batch | Committed run IDs have no batch prefix. They don't collide across the three files, because each file holds different provider labels. | The fixed runner prefixes every run ID with a per-invocation batch ID, and the report refuses a run ID found in more than one file. The report also refuses legacy and strict traces together, and any run ID neither runner writes. |

## Setup

### Inputs, identical for every provider

- **Frames:** `crates/fd-daemon/fixtures/prefill/frame_a.png` and `frame_b.png`. These are synthetic 800×500 PNGs (25 KB and 21 KB), drawn by `make_frames.swift`, with labeled targets at known coordinates. Frame B removes the Save, Cancel and Export buttons, adds a Close button and reorders the contact list.
- **Commands:** "Click Save." / "Click Save, no, Cancel." / "Open the chat with Priya Raman." / "Click Export.". The vision runs use the reference text, so recognition errors do not leak into the vision comparison. The later step is always "Click Close." on frame B.
- **Tools:** all 8 `desktop_tool_declarations()`. Anthropic receives them as `input_schema` and OpenRouter as `function` tools.
- **Scoring:** the fixed runner scores a click only if the stream ended with a normal stop or finish reason (`tool_use`, `end_turn` or `stop_sequence` from Anthropic, `tool_calls` or `stop` from OpenRouter) and held exactly one tool call: one `execute_action_burst` with one left single-click inside the target rectangle. Otherwise the attempt ends with `step_failed` (`incomplete_response` or `invalid_tool_call`). A truncated response, such as `max_tokens` or `length`, is `incomplete_response` even when its first click parses. The committed traces were scored under the old rule: a one-step click whose position landed inside the target rectangle.
- **Session prompt:** the system prompt starts with a per-command session nonce. Without it, a cache entry left by an earlier trial would make a cold run look warm.
- **Timing:** every vision trial assumes 1.5 s of speech. The first-action timer starts at speech end. The later-step timer starts at a fresh observation of frame B.
- **Effect:** a validated, on-target click is dispatched through the real `BurstExecutor` to `MockOsDriver`, and the effect is a mock capture. "Effect" is therefore the validated-call time plus less than 0.2 ms. Measuring real UI effect needs the Mac host from CHA-3.

### Conditions

1. **Post-speech upload.** At speech end, take the frame, base64-encode it and send a cold request. The request has no `cache_control`.
2. **Local preparation during speech.** At speech onset, base64-encode the frame, which is an existing PNG. At speech end, add the transcript and send a cold request. No screen capture happens in either arm.
3. **Opt-in prefill.** At speech onset, send a warm-up request with the same prefix. Anthropic gets `max_tokens: 0`, with `cache_control: ephemeral` on the image block. OpenRouter gets `max_tokens: 1`. At speech end, if the session and frame bytes are unchanged (`PrefixKey`), send the completion with the same cache marker. Otherwise emit `prefix_stale` and send a cold request with the new frame. The warm-up response is parsed for usage only, and its output is discarded. The fixed runner also records when the warm-up returned (`prefill_done`) and whether it had returned when the completion was sent (`prefix_ready`).

### Strata

The name case is a **stale stress case**: the contact list moves before speech ends, so a warmed frame is stale. It is reported separately from the other three cases, which are the **paired cases**, and the two strata are never pooled. Each trial's case comes from its seed. In the committed run, only the prefill arm saw the moved list, in 2 of 8 trials (1 of 5 for Sonnet). The fixed runner moves the list in every arm.

### Models and settings

| Provider | Model | Settings |
|---|---|---|
| Anthropic Messages API, direct | `claude-haiku-5-5` | `thinking: disabled`, `output_config.effort: low`, `tool_choice: auto`, `max_tokens: 1024`, streamed, `anthropic-version: 2023-06-01` |
| Anthropic Messages API, direct | `claude-sonnet-5-5` | Same as Haiku, except `thinking: between_tools`, because Sonnet 5.5 rejects `disabled` |
| OpenRouter chat completions | `nvidia/nemotron-3.5-super-vl` | `provider.order: ["together"]`, `allow_fallbacks: false`, `reasoning.enabled: false`, `tool_choice: auto`, `max_tokens: 1024`, streamed, image sent as a data URI. Clicks are rescaled from a 0–1000 grid (`+mille`) |
| OpenRouter `/api/v1/audio/transcriptions` | `openai/whisper-large-v3-turbo` pinned to `groq` | `language: en`, JSON response, base64 WAV body |
| OpenRouter `/api/v1/audio/transcriptions` | `deepgram/nova-3` pinned to `deepgram` | Same as Whisper |

Every provider request, including STT, has a 60 s timeout. Before each paid request, the runner checks the budget, including before the later step, once the warm-up's cost is known. It stops if known spend has passed the cap, or if any recorded call has unknown cost. The partial trace is written in both cases.

**Why Nemotron on Together:** OpenRouter's `/api/v1/models` and `/models/{id}/endpoints` APIs list image input, `tools`, `tool_choice` and `supports_implicit_caching: true` for the Together endpoint. Its cache-read price is $0.02/MTok against $0.15/MTok for input. Other fast endpoints were candidates too (Fireworks, BaseTen, Cerebras). Cerebras does not discount cache reads.

**Nemotron's coordinate grid:** asked for points in an 800×500 frame, Nemotron answered in a 0–1000 grid, for example `[848, 836]` for the Save button centered at (680, 422). The runner rescales clicks for this model only. Every OpenRouter latency includes the OpenRouter hop.

## First action and later steps

Times are in milliseconds and given as median / p95. p95 is nearest-rank and only exploratory at this N. Latency comes only from steps that reached their target under the old position-only rule. N is the number of those steps. Click accuracy under the fixed rule is unavailable until rerun.

### Paired cases (short, correction, chatter)

| Condition | Provider | First action N | First token | Validated call | Effect | Later steps N | First token | Validated call | Effect |
|---|---|---|---|---|---|---|---|---|---|
| Post-speech | Haiku 5.5 | 6/6 | 680 / 902 | 970 / 1177 | 970 / 1177 | 6/6 | 615 / 767 | 847 / 892 | 847 / 892 |
| Local preparation | Haiku 5.5 | 6/6 | 644 / 858 | 989 / 1267 | 989 / 1267 | 6/6 | 586 / 748 | 844 / 1012 | 845 / 1012 |
| Prefill | Haiku 5.5 | 6/6 | 639 / 999 | 990 / 1253 | 990 / 1253 | 6/6 | 581 / 623 | 842 / 887 | 842 / 887 |
| Post-speech | Sonnet 5.5 | 4/4 | 700 / 841 | 1230 / 1276 | 1230 / 1276 | 4/4 | 1058 / 1430 | 1496 / 1859 | 1496 / 1859 |
| Local preparation | Sonnet 5.5 | 4/4 | 772 / 1052 | 1266 / 1480 | 1266 / 1480 | 4/4 | 833 / 888 | 1306 / 1348 | 1306 / 1348 |
| Prefill | Sonnet 5.5 | 4/4 | 754 / 839 | 1224 / 1446 | 1224 / 1446 | 4/4 | 775 / 3012 | 1244 / 3348 | 1244 / 3348 |
| Post-speech | Nemotron VL on Together | 6/6 | 402 / 521 | 572 / 661 | 572 / 661 | 5/6 | 364 / 409 | 494 / 658 | 494 / 658 |
| Local preparation | Nemotron VL on Together | 5/6 | 356 / 432 | 570 / 996 | 571 / 996 | 6/6 | 359 / 525 | 511 / 678 | 511 / 678 |
| Prefill | Nemotron VL on Together | 5/6 | 340 / 457 | 479 / 605 | 479 / 605 | 6/6 | 460 / 787 | 577 / 961 | 577 / 961 |

Nemotron's paired first-action N differs by arm: 6 post-speech, 5 local preparation and 5 prefill. Trial 5 failed validation in local preparation and in prefill: both answers were bursts with more than one step. Each arm's median comes from its own successful steps, not from a common set of seeds.

### Stale stress case (name), each arm on its own

In the committed run, only the prefill arm saw the moved list. The post-speech and local-preparation rows are the name case on the unchanged frame, so they are not a comparison for the prefill row. For legacy traces, the report labels this stratum as legacy, with the frame moved in the prefill arm only, so its arms are not comparable.

| Condition | Provider | First action N | First token | Validated call | Effect | Later steps N | First token | Validated call | Effect |
|---|---|---|---|---|---|---|---|---|---|
| Post-speech, frame unchanged | Haiku 5.5 | 2/2 | 777 / 1049 | 1065 / 1351 | 1065 / 1351 | 2/2 | 550 / 581 | 826 / 874 | 826 / 874 |
| Local preparation, frame unchanged | Haiku 5.5 | 2/2 | 590 / 755 | 869 / 980 | 869 / 980 | 2/2 | 748 / 814 | 1027 / 1106 | 1027 / 1106 |
| Prefill, frame moved, prefix rejected | Haiku 5.5 | 2/2 | 687 / 887 | 958 / 1164 | 959 / 1164 | 2/2 | 662 / 774 | 931 / 1032 | 931 / 1032 |
| Post-speech, frame unchanged | Sonnet 5.5 | 1/1 | 835 | 1288 | 1288 | 1/1 | 794 | 1244 | 1244 |
| Local preparation, frame unchanged | Sonnet 5.5 | 1/1 | 1435 | 1898 | 1898 | 1/1 | 820 | 1281 | 1281 |
| Prefill, frame moved, prefix rejected | Sonnet 5.5 | 1/1 | 702 | 1156 | 1156 | 1/1 | 894 | 1291 | 1291 |
| Post-speech, frame unchanged | Nemotron VL on Together | 2/2 | 371 / 438 | 501 / 556 | 502 / 556 | 2/2 | 355 / 356 | 499 / 506 | 499 / 506 |
| Local preparation, frame unchanged | Nemotron VL on Together | 2/2 | 390 / 443 | 477 / 479 | 477 / 479 | 2/2 | 403 / 447 | 506 / 516 | 506 / 516 |
| Prefill, frame moved, prefix rejected | Nemotron VL on Together | 2/2 | 518 / 661 | 605 / 690 | 605 / 690 | 2/2 | 336 / 340 | 498 / 533 | 498 / 534 |

- Under the old rule, Nemotron missed three steps, all in the paired cases. Two were bursts with more than one step, which validation rejected. The third was a Close click at y = 72.5, just above the button, which starts at y = 80.
- The later step never uses prefill. It always sends a cold, full request with a fresh frame.
- On the stale path, prefill sent the warm-up and then a full cold request with the new frame. From speech end to validated call it took 753 and 1164 ms for Haiku, 1156 ms for Sonnet, and 690 and 520 ms for Nemotron.

## Prefill cache and cost

Cost per hour assumes 60 commands an hour. A command is one first action plus one later step. Every call counts, including warm-ups that were wasted.

| Provider | Stratum | Attempted | Stale, rejected | Overlapped | Eligible | Confirmed hits | Hits per attempt | Wasted warm-ups |
|---|---|---|---|---|---|---|---|---|
| Haiku 5.5 | Paired | 6 | 0 | unavailable until rerun | 6 | 6 | 6/6 | 0 |
| Haiku 5.5 | Stale stress | 2 | 2 | n/a | 0 | 0 | 0/2 | 2 |
| Sonnet 5.5 | Paired | 4 | 0 | unavailable until rerun | 4 | 4 | 4/4 | 0 |
| Sonnet 5.5 | Stale stress | 1 | 1 | n/a | 0 | 0 | 0/1 | 1 |
| Nemotron VL on Together | Paired | 6 | 0 | unavailable until rerun | unknown | 0 | 0/6 | 6 |
| Nemotron VL on Together | Stale stress | 2 | 2 | n/a | 0 | 0 | 0/2 | 2 |

Prefix tokens per warm-up were 6,968–6,974 for Haiku and 6,967–6,971 for Sonnet, against a 512-token cache minimum. Nemotron's prefix size and cache minimum are unknown, and neither is documented.

| Provider | Cold, per command | Cold, per hour | Prefill, paired, per command | Prefill, paired, per hour | Prefill, stale, per command | Warm-up call | Completion after a cache hit |
|---|---|---|---|---|---|---|---|
| Haiku 5.5 | $0.001515 | $0.0909 | $0.001760 | $0.1056 | $0.002382 | $0.000872–0.000873 | $0.000126–0.000154 (cold: $0.000753–0.000782) |
| Sonnet 5.5 | $0.030149 | $1.8089 | $0.034374 | $2.0624 | $0.047622 | $0.017442–0.017452 | $0.0018–0.0021 (cold: $0.0151–0.0152) |
| Nemotron VL on Together | $0.001717 | $0.1030 | $0.002533 | $0.1520 | $0.002531 | about $0.00082 | no hits |

- **Cold** is post-speech upload in the paired cases.
- **Overlapped** means the completion was sent before the warm-up returned. The fixed runner records this with `prefix_ready` and never counts an overlapped run as eligible or as a hit. The committed traces don't record it.
- **Eligible** means the warm-up reported a cache write or read. Anthropic reports both. OpenRouter's implicit caching reports no writes, so eligibility is unknown for Nemotron.
- **Confirmed** means the completion reported `cache_read_input_tokens > 0` (Anthropic) or `prompt_tokens_details.cached_tokens > 0` (OpenRouter). All 56 Nemotron calls reported `cached_tokens: 0`. That includes later steps, which share the session prompt and tools with step 0. Together's implicit caching never hit on this endpoint.
- Anthropic costs are computed from the reported tokens at list prices: Haiku 5.5 charges $0.10 input, $0.125 for 5-minute cache writes, $0.01 for cache reads and $0.50 output per MTok. Sonnet 5.5 charges $2, $2.50, $0.10 and $10. OpenRouter costs are its returned `usage.cost`. No call in these traces had unknown cost. Cost is integer micro-USD throughout.
- No speculative output became an action. Warm-up responses are parsed only for usage (`Live::warm` returns `Usage`), and Anthropic warm-ups use `max_tokens: 0`, so they produce no output at all.

## Recognition

Each case ran 5 times per model. The audio is synthetic speech from macOS `say` (Samantha for the user, Daniel for chatter, Karen for playback), converted with `afconvert` to 16 kHz mono WAV and mixed in Rust. It is generated at run time into `target/cha7/audio`, which git ignores.

- **Delay** runs from speech end to the final transcript. It covers the base64 encode, the upload, recognition and the OpenRouter hop. Local voice-activity endpointing (the silence hangover before speech is declared ended) is not included.
- A **false trigger** is a non-empty transcript for audio with no command.
- A reply that is not a success with a `text` field is recorded as `step_failed` (`incomplete_response`) and is never scored, so an error object can't pass as a clean playback trial.

| Case | Deepgram Nova-3: delay median / p95 | Word errors | False triggers | Whisper v3 turbo (Groq): delay median / p95 | Word errors | False triggers |
|---|---|---|---|---|---|---|
| Short command | 339 / 449 ms | 0/10 | 0 | 659 / 738 ms | 0/10 | 0 |
| Correction ("Save, no, Cancel") | 390 / 655 ms | 0/20 | 0 | 610 / 652 ms | 0/20 | 0 |
| Name ("Priya Raman") | 408 / 1037 ms | 0/30 | 0 | 628 / 684 ms | 5/30 ("Rahman") | 0 |
| Room chatter at 0.3 gain | 385 / 895 ms | 25/10 (inserted "Last night. It went overtime.") | 0 | 575 / 668 ms | 0/10 | 0 |
| Speaker playback only | 434 / 715 ms | 45/0 | **5/5** | 521 / 691 ms | 45/0 | **5/5** |
| Cost | $0.000163 per command, $0.0098 per hour | | | $0.000111 per command, $0.0067 per hour | | |

- **Streaming recognition is unavailable through OpenRouter.** The `/api/v1/audio/transcriptions` docs describe batch JSON or multipart requests only. No transcription model in `/api/v1/audio/transcriptions/models` lists a streaming parameter, including `nvidia/nemotron-3.5-asr-streaming-multilingual-0.6b`, which OpenRouter exposes as batch only. The table above is batch delay.
- **Local recognition was not run.** No `whisper-cli`, `whisper-cpp` or `whisper` binary is on PATH, and the ticket rules out installing one. Memory and install size are unknown.
- **False interruptions:** both recognizers transcribed every speaker-playback clip, so without echo cancellation or speaker separation, playback starts a command turn every time. Deepgram also merged quieter background speech into the command.
- **End to end,** a batch pipeline adds recognition delay (about 0.34–0.66 s median) before the vision timer above starts.

## Unavailable until rerun

These need a new paid run with the fixed runner:

- **Click accuracy under the fixed rule** for all three vision models. The traces don't record mouse button, click count or extra tool calls.
- **Warm-up readiness:** whether each completion was sent after its warm-up returned, and prefill latency with overlapped runs excluded.
- **Stale stress case across arms:** the fixed runner moves the list in every arm, so all three arms face the same changed frame.

## Still tracked in CHA-7

- **Local recognition:** not run, because no local recognizer is installed and installing one was out of scope.
- **Streaming recognition:** unavailable through OpenRouter. Batch delay was measured instead.
- **Memory and install size** of a local recognizer.
- **Real capture and encoding:** the local-preparation arm measured only base64 encoding of an existing PNG.

## Other acceptance checks not fully met

- **Endpoint delay:** measured as speech end to final transcript. It does not include voice-activity hangover on a live microphone.
- **Effect:** observed on `MockOsDriver`, not on a real window.
- **Cache minimum and eligibility for the OpenRouter endpoint:** unknown. Neither OpenRouter nor Together documents a minimum for this model, and implicit caching reports no writes.
