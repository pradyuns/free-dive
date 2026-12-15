# CHA-7: transcription and speech-onset prefill results

Live run on 2026-12-14 from one Mac on a home network. Total live spend was **$0.60**, including probes. The cap was $5.

Raw traces are in `crates/fd-daemon/fixtures/live/`. They hold timings, token counts and costs only. To reproduce every table below:

```sh
cargo run -p fd-daemon -- prefill report crates/fd-daemon/fixtures/live/cha7-*.jsonl
```

## Summary

- **Opt-in prefill works, but it did not shorten the first action.** With Anthropic, the warm-up cached the whole prefix (tools, system prompt and frame, about 6,970 tokens), and 6 of 8 Haiku completions and 4 of 5 Sonnet completions read it back in full. The other trials were stale by design and were rejected. Time to first token did not change beyond noise: Haiku took 639 ms with prefill and 680 ms cold, and Sonnet took 754 ms with a reusable prefix and 755 ms cold. Prefill added 23–26% to the cost of each command. At this prefix size, don't enable paid prefill for the first action.
- **Preparing the frame during speech saves nothing we can measure.** Encoding an 800×500 PNG takes under 1 ms. The differences between the post-speech and local-preparation runs are network noise.
- **The low-latency endpoint is about twice as fast, but less accurate.** Nemotron 3.5 Super VL on Together, through OpenRouter, returned a validated call in about 0.5 s. Haiku took about 0.95 s and Sonnet about 1.25 s. Nemotron cost about the same per command as Haiku. It hit 45 of 48 targets, against 48 of 48 for Haiku and 30 of 30 for Sonnet. It answers in a 0–1000 grid, so its clicks must be rescaled. It reported no cache hits.
- **Speech-to-text:** OpenRouter offers no streaming transcription, so only batch requests were measured. Deepgram Nova-3 was fastest, with a median of 0.34–0.43 s, but it transcribed the background chatter as part of the command. Whisper large-v3-turbo on Groq ignored the chatter but took about 0.6 s and misspelled the name. Both recognizers transcribed speaker playback every time, which would cause a false interruption. Local recognition was not run.

## Setup

### Inputs, identical for every provider

- **Frames:** `crates/fd-daemon/fixtures/prefill/frame_a.png` and `frame_b.png`. These are synthetic 800×500 PNGs (25 KB and 21 KB), drawn by `make_frames.swift`, with labeled targets at known coordinates. Frame B removes the Save, Cancel and Export buttons, adds a Close button and reorders the contact list.
- **Commands:** "Click Save." / "Click Save, no, Cancel." / "Open the chat with Priya Raman." / "Click Export.". The vision runs use the reference text, so recognition errors do not leak into the vision comparison. The later step is always "Click Close." on frame B.
- **Tools:** all 8 `desktop_tool_declarations()`. Anthropic receives them as `input_schema` and OpenRouter as `function` tools. The click is scored only if it decodes into a one-step `execute_action_burst` that lands inside the target rectangle.
- **Session prompt:** the system prompt starts with a per-command session nonce. Without it, a cache entry left by an earlier trial would make a cold run look warm.
- **Timing:** every vision trial assumes 1.5 s of speech. The first-action timer starts at speech end. The later-step timer starts at a fresh observation of frame B.
- **Effect:** a validated, on-target click is dispatched through the real `BurstExecutor` to `MockOsDriver`, and the effect is a mock capture. "Effect" is therefore the validated-call time plus less than 0.2 ms. Measuring real UI effect needs the Mac host from CHA-3.

### Conditions

1. **Post-speech upload.** At speech end, capture the frame, encode it and send a cold request. The request has no `cache_control`.
2. **Local preparation during speech.** Capture and encode the frame at speech onset. At speech end, add the transcript and send a cold request.
3. **Opt-in prefill.** At speech onset, send a warm-up request with the same prefix. Anthropic gets `max_tokens: 0`, with `cache_control: ephemeral` on the image block. OpenRouter gets `max_tokens: 1`. At speech end, if the session and frame bytes are unchanged (`PrefixKey`), send the completion with the same cache marker. Otherwise emit `prefix_stale` and send a cold request with the new frame. The warm-up response is parsed for usage only, and its output is discarded. Prefill trials of the name case swap to frame B at speech end, which exercises the stale path in 2 of 8 trials (1 of 5 for Sonnet).

### Models and settings

| Provider | Model | Settings |
|---|---|---|
| Anthropic Messages API, direct | `claude-haiku-5-5` | `thinking: disabled`, `output_config.effort: low`, `tool_choice: auto`, `max_tokens: 1024`, streamed, `anthropic-version: 2023-06-01` |
| Anthropic Messages API, direct | `claude-sonnet-5-5` | Same as Haiku, except `thinking: between_tools`, because Sonnet 5.5 rejects `disabled` |
| OpenRouter chat completions | `nvidia/nemotron-3.5-super-vl` | `provider.order: ["together"]`, `allow_fallbacks: false`, `reasoning.enabled: false`, `tool_choice: auto`, `max_tokens: 1024`, streamed, image sent as a data URI. Clicks are rescaled from a 0–1000 grid (`+mille`) |
| OpenRouter `/api/v1/audio/transcriptions` | `openai/whisper-large-v3-turbo` pinned to `groq` | `language: en`, JSON response, base64 WAV body |
| OpenRouter `/api/v1/audio/transcriptions` | `deepgram/nova-3` pinned to `deepgram` | Same as Whisper |

**Why Nemotron on Together:** OpenRouter's `/api/v1/models` and `/models/{id}/endpoints` APIs list image input, `tools`, `tool_choice` and `supports_implicit_caching: true` for the Together endpoint. Its cache-read price is $0.02/MTok against $0.15/MTok for input. Other fast endpoints were candidates too (Fireworks, BaseTen, Cerebras). Cerebras does not discount cache reads.

**Nemotron's coordinate grid:** asked for points in an 800×500 frame, Nemotron answered in a 0–1000 grid, for example `[848, 836]` for the Save button centered at (680, 422). The runner rescales clicks for this model only. Every OpenRouter latency includes the OpenRouter hop.

## First action and later steps

Times are in milliseconds and given as median / p95. p95 is nearest-rank and only exploratory at this N. Latency comes only from steps that reached their target. N is the number of those steps.

| Condition | Provider | First action N | First token | Validated call | Effect | Later steps N | First token | Validated call | Effect |
|---|---|---|---|---|---|---|---|---|---|
| Post-speech | Haiku 5.5 | 8/8 | 680 / 1049 | 970 / 1351 | 970 / 1351 | 8/8 | 595 / 767 | 847 / 892 | 847 / 892 |
| Local preparation | Haiku 5.5 | 8/8 | 644 / 858 | 942 / 1267 | 942 / 1267 | 8/8 | 619 / 814 | 883 / 1106 | 883 / 1106 |
| Prefill, all trials | Haiku 5.5 | 8/8 | 639 / 999 | 990 / 1253 | 990 / 1253 | 8/8 | 581 / 775 | 842 / 1032 | 842 / 1032 |
| Prefill, reusable prefix only | Haiku 5.5 | 6/6 | 639 / 999 | 990 / 1253 | 990 / 1253 | 6/6 | 581 / 623 | 842 / 887 | 842 / 887 |
| Post-speech | Sonnet 5.5 | 5/5 | 755 / 841 | 1272 / 1288 | 1272 / 1288 | 5/5 | 852 / 1430 | 1304 / 1859 | 1304 / 1859 |
| Local preparation | Sonnet 5.5 | 5/5 | 834 / 1435 | 1281 / 1898 | 1281 / 1898 | 5/5 | 820 / 888 | 1287 / 1348 | 1287 / 1348 |
| Prefill, all trials | Sonnet 5.5 | 5/5 | 702 / 839 | 1214 / 1446 | 1214 / 1446 | 5/5 | 790 / 3012 | 1248 / 3348 | 1248 / 3348 |
| Prefill, reusable prefix only | Sonnet 5.5 | 4/4 | 754 / 839 | 1224 / 1446 | 1224 / 1446 | 4/4 | 775 / 3012 | 1244 / 3348 | 1244 / 3348 |
| Post-speech | Nemotron VL on Together | 8/8 | 400 / 521 | 528 / 661 | 528 / 661 | 7/8 | 356 / 409 | 494 / 658 | 494 / 658 |
| Local preparation | Nemotron VL on Together | 7/8 | 357 / 443 | 504 / 996 | 504 / 997 | 8/8 | 360 / 525 | 511 / 678 | 511 / 678 |
| Prefill, all trials | Nemotron VL on Together | 7/8 | 357 / 661 | 497 / 690 | 497 / 690 | 8/8 | 368 / 787 | 506 / 961 | 506 / 961 |
| Prefill, reusable prefix only | Nemotron VL on Together | 5/6 | 340 / 457 | 479 / 605 | 479 / 605 | 6/6 | 460 / 787 | 577 / 961 | 577 / 961 |

- Nemotron missed three steps. Two were bursts with more than one step, which validation rejected. The third was a Close click at y = 72.5, just above the button, which starts at y = 80.
- The later step never uses prefill. It always sends a cold, full request with a fresh frame.
- Stale-path first action, from speech end to validated call: Haiku 753 and 1164 ms, Sonnet 1156 ms, Nemotron 690 and 520 ms. These trials sent the warm-up and then a full cold request.

## Prefill cache and cost

Cost per hour assumes 60 commands an hour. A command is one first action plus one later step. Every call counts, including warm-ups that were wasted.

| Provider | Attempted | Stale, rejected | Eligible | Confirmed hits | Hits per attempt | Wasted warm-ups | Prefix tokens | Cache minimum |
|---|---|---|---|---|---|---|---|---|
| Haiku 5.5 | 8 | 2 | 6 | 6 | 6/8 | 2 | 6,968–6,974 per warm-up | 512 tokens |
| Sonnet 5.5 | 5 | 1 | 4 | 4 | 4/5 | 1 | 6,967–6,971 per warm-up | 512 tokens |
| Nemotron VL on Together | 8 | 2 | unknown | 0 | 0/8 | 8 | unknown | unknown, not documented |

| Provider | Cold, per command | Cold, per hour | Prefill, per command | Prefill, per hour | Warm-up call | Completion after a cache hit |
|---|---|---|---|---|---|---|
| Haiku 5.5 | $0.001514 | $0.0908 | $0.001915 | $0.1149 | $0.000872–0.000873 | $0.000127 (cold: $0.000753) |
| Sonnet 5.5 | $0.030152 | $1.8091 | $0.037023 | $2.2214 | $0.017442–0.017452 | $0.0018–0.0021 (cold: about $0.0151) |
| Nemotron VL on Together | $0.001717 | $0.1030 | $0.002533 | $0.1520 | about $0.00082 | no hits |

- **Eligible** means the warm-up reported a cache write or read. Anthropic reports both. OpenRouter's implicit caching reports no writes, so eligibility is unknown for Nemotron.
- **Confirmed** means the completion reported `cache_read_input_tokens > 0` (Anthropic) or `prompt_tokens_details.cached_tokens > 0` (OpenRouter). All 56 Nemotron calls reported `cached_tokens: 0`. That includes later steps, which share the session prompt and tools with step 0. Together's implicit caching never hit on this endpoint.
- Anthropic costs are computed from the reported tokens at list prices: Haiku 5.5 charges $0.10 input, $0.125 for 5-minute cache writes, $0.01 for cache reads and $0.50 output per MTok. Sonnet 5.5 charges $2, $2.50, $0.10 and $10. OpenRouter costs are its returned `usage.cost`. No call in these traces had unknown cost. Cost is integer micro-USD throughout.
- No speculative output became an action. Warm-up responses are parsed only for usage (`Live::warm` returns `Usage`), and Anthropic warm-ups use `max_tokens: 0`, so they produce no output at all.

## Recognition

Each case ran 5 times per model. The audio is synthetic speech from macOS `say` (Samantha for the user, Daniel for chatter, Karen for playback), converted with `afconvert` to 16 kHz mono WAV and mixed in Rust. It is generated at run time into `target/cha7/audio`, which git ignores.

- **Delay** runs from speech end to the final transcript. It covers the base64 encode, the upload, recognition and the OpenRouter hop. Local voice-activity endpointing (the silence hangover before speech is declared ended) is not included.
- A **false trigger** is a non-empty transcript for audio with no command.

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

## Acceptance checks not fully met

- **Local recognition and its memory:** not run, because no local recognizer is installed and installing one was out of scope.
- **Streaming recognition:** unavailable through OpenRouter. Batch delay was measured instead.
- **Endpoint delay:** measured as speech end to final transcript. It does not include voice-activity hangover on a live microphone.
- **Effect:** observed on `MockOsDriver`, not on a real window.
- **Cache minimum and eligibility for the OpenRouter endpoint:** unknown. Neither OpenRouter nor Together documents a minimum for this model, and implicit caching reports no writes.
