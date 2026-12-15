# CHA-6: direct mic input with OpenAI Realtime and Gemini Live

Runs from 2026-12-14 through OpenRouter's realtime WebSocket, which is in public alpha. **Every latency below includes the OpenRouter hop**: client → OpenRouter → provider. These are not direct-provider numbers. N is small and p95 is exploratory.

Reproduce with `OPENROUTER_API_KEY=… cargo run -p fd-daemon -- realtime --trials 2 --frame-ms 1000` (and `--trials 1 --frame-ms 333`). Re-summarize the committed traces offline with `cargo run -p fd-daemon -- realtime summarize crates/fd-daemon/fixtures/live/<file>.jsonl`.

## Endpoint and settings actually used

| | `openai/gpt-realtime-2.1` | `google/gemini-3.8-live` |
|---|---|---|
| URL | `wss://openrouter.ai/api/alpha/realtime?model=openai%2Fgpt-realtime-2.1` | `wss://openrouter.ai/api/alpha/realtime?model=google%2Fgemini-3.8-live` |
| Auth | `Authorization` header, bearer scheme, key from `OPENROUTER_API_KEY` | same |
| Protocol | OpenAI Realtime events | OpenAI Realtime events, translated by OpenRouter |
| Upstream (`session.created`) | model `gpt-realtime-2.1` | model `google/gemini-3.8-live`, served by Google AI Studio |
| `output_modalities` | `["text"]` | `["audio"]`. `["text"]` makes the provider close the session (code 1007) |
| Input audio | `audio/pcm`, 24 kHz mono PCM16 | same |
| Turn detection | `server_vad`, `silence_duration_ms: 500`, `create_response: true`, `interrupt_response: true` | same requested |
| Tools | the 8 `desktop_tool_declarations()` as `function` tools, `tool_choice: auto` | same |
| Effective config echoed in `session.updated` | yes. Threshold 0.5, `prefix_padding_ms` 400, silence 500 ms, `truncation: auto`, input transcription off | no. Only the session id and model come back, so effective settings cannot be verified |

The instructions describe the screen as 960×540 logical points and ask for one `execute_action_burst` click at the target's center (`INSTRUCTIONS` in `crates/fd-daemon/src/realtime.rs`).

### Inputs (identical for both)

- **Speech**: macOS `say` (default voice) → `afconvert` to 24 kHz mono PCM16, generated at run time under `target/realtime/audio/` (not committed). Trailing silence is trimmed. The audio streams in 20 ms chunks at real-time pace after 200 ms of lead-in silence, then silence continues like a live mic.
- **Screen**: `crates/fd-daemon/fixtures/realtime/screen.png`, a synthetic 960×540 PNG (33 KB) with labeled controls at known rectangles. It is sent as an `input_image` conversation item every `frame_ms` from session start.
- **Click cases** (5): Save, Export, open the settings, search field, Share. Scored correct if the first click lands inside the requested control's rectangle.
- **Correction cases** (5): a command, then a correction such as "No, click Cancel instead". The correction starts streaming the moment the first command's `response.created` arrives, so it overlaps the reply. Timings and scoring use the correction.
- **Dispatch and effect**: a correct call is authorized and dispatched through `BurstExecutor` and `MockOsDriver`. There is no real desktop, so `effect_observed` equals `tool_validated` plus microseconds.

## Capability matrix

| Capability | gpt-realtime-2.1 | gemini-3.8-live |
|---|---|---|
| Text output, no audio | Yes. 0 audio tokens across 30 sessions | **Unavailable via OpenRouter**: text-only closes the session (1007). Audio was requested, but 0 audio deltas arrived in 30 sessions because every reply was a tool call. Nothing was played |
| Tool calls | Yes. Arguments stream as deltas | Yes. The whole call arrives at turn end, with no deltas |
| Image cadence | 1 fps and 3 fps accepted, no errors | 1 fps and 3 fps accepted, no errors |
| `speech_started` (needed for client barge-in) | Yes | **Not sent** |
| Server interruption of a reply | Yes. 15/15 first replies cancelled when the correction began | **Unavailable via OpenRouter** (model page: "Cancel a reply: No"). In 15/15 correction runs, the first command's tool call was already complete before the correction started |
| Context compression | `truncation: auto` echoed (OpenAI's own). Not exercised by these short sessions | Sliding-window compression **unavailable via OpenRouter** |
| Reconnection / resumption | No resume. A reconnect opens a new session (setup below) and must resend context | Session resumption **unavailable via OpenRouter**. A reconnect opens a new session |
| Usage reporting | Per-response tokens. OpenRouter's `openrouter.session.cost` matched token pricing within 1 micro-USD in all 30 sessions | `usage: null`. Only OpenRouter's cumulative `openrouter.session.cost`, sent after each reply and at close |
| Click coordinates | Logical points, as declared | **Thousandths of the screen** in 26/30 runs, even when told "x from 0 to 960 and y from 0 to 540, not normalized" |

## Results

From the end of the final command's speech. `tool call*` and `first token*` count every complete call, right target or not. `effect` counts correct dispatched clicks only. Frame age runs from sending the newest frame the model had when its reply started to the validated call. Setup runs from the connection attempt to `session.updated`.

### 1 frame per second (N = 10 per row)

| Model, condition | Correct | Recognition | First token* | Tool call* | Effect (n) | Frame age | Setup |
|---|---|---|---|---|---|---|---|
| gpt, click | 9/10 | 715 / 775 | 1429 / 2520 | 2333 / 2900 | 2331 / 2900 (9) | 2429 / 2801 | 3985 / 6553 |
| gpt, correction | 9/10 | 727 / 1445 | 2064 / 2681 | 2622 / 3136 | 2538 / 3136 (9) | 2102 / 3035 | 3722 / 4303 |
| gemini, click | 2/10 (+8 thousandths) | 1878 / 6964 | 1879 / 6964 | 1879 / 6964 | 4511 / 6964 (2) | 218 / 916 | 2902 / 4761 |
| gemini, correction | 0/10 (+10 thousandths) | 1655 / 2388 | 1655 / 2391 | 1655 / 2391 | n = 0 | 609 / 1000 | 3063 / 4016 |

Median / p95 in ms.

### 3 frames per second (N = 5 per row)

| Model, condition | Correct | Recognition | First token* | Tool call* | Effect (n) | Frame age | Setup |
|---|---|---|---|---|---|---|---|
| gpt, click | 4/5 | 722 / 795 | 1627 / 2204 | 2396 / 2923 | 2364 / 2923 (4) | 1891 / 2377 | 3782 / 4716 |
| gpt, correction | 5/5 | 722 / 756 | 2389 / 3511 | 2692 / 3701 | 2692 / 3701 (5) | 2223 / 3051 | 3629 / 4235 |
| gemini, click | 1/5 (+4 thousandths) | 1889 / 4819 | 1889 / 4819 | 1889 / 4819 | 2085 (1) | 116 / 285 | 3058 / 3846 |
| gemini, correction | 1/5 (+4 thousandths) | 1850 / 2642 | 1850 / 2642 | 1850 / 2642 | 2642 (1) | 206 / 326 | 2706 / 4752 |

### Cost

The cost source is OpenRouter's reported session cost for all 60 sessions. For gpt it matches the per-response token usage priced at the model page rates, to within 1 micro-USD of rounding. Money is kept as integer micro-USD in the traces. Per hour is cost divided by the summed session wall time, so it reflects these short, mostly idle sessions with frames streaming. It does not estimate a continuously talking user.

| Model, condition | Sessions | Total | Per session | Per hour | Audio out |
|---|---|---|---|---|---|
| gpt, click, 1 fps | 10 | $0.1725 | $0.0172 | $19.21 | 0 tokens, $0 |
| gpt, correction, 1 fps | 10 | $0.1938 | $0.0194 | $11.82 | 0 tokens, $0 |
| gpt, click, 3 fps | 5 | $0.0984 | $0.0197 | $21.67 | 0 tokens, $0 |
| gpt, correction, 3 fps | 5 | $0.1222 | $0.0244 | $13.88 | 0 tokens, $0 |
| gemini, click, 1 fps | 10 | $0.0626 | $0.0063 | $6.49 | none received |
| gemini, correction, 1 fps | 10 | $0.1346 | $0.0135 | $6.49 | none received |
| gemini, click, 3 fps | 5 | $0.0363 | $0.0073 | $7.38 | none received |
| gemini, correction, 3 fps | 5 | $0.0912 | $0.0182 | $9.70 | none received |

At 1 fps, gpt input was 58,290 text, 22,933 image and 613 audio tokens over 30 responses, with 17,416 cached. The instructions plus 8 tool schemas, about 2,800 text tokens per response, cost more than the frames. Gemini gives no breakdown. The key's total usage for this ticket, including probes, was $1.25 per OpenRouter's `/api/v1/key`.

## Findings

- **gpt-realtime-2.1** follows the declared coordinates and cancels a reply on barge-in. Its median complete call arrives 2.3–2.7 s after speech ends. About 0.7 s of that is server VAD (500 ms of silence), and about 1.5 s is generation through OpenRouter. Going from 1 fps to 3 fps cut median click frame age by about 0.5 s; correction frame age did not improve (2.10 → 2.22 s). Per-session cost rose 15–26%.
- **gemini-3.8-live via OpenRouter** returns end-of-speech, transcript, reply and the whole tool call within the same millisecond. So recognition, first token and tool call cannot be separated: about 1.65–1.9 s after speech ends, with outliers up to 7 s. It cannot cancel a reply and never sends `speech_started`. In every correction run, the first command's call was complete before the correction began, and a live system would have executed it. Its clicks were on target in every run once read as thousandths (26) or points (4). An adapter would need to rescale its coordinates.
- **Setup is slow on both**: 2.4–6.6 s from connect to a configured session. Nearly all of it comes before `session.created`; applying the config takes 0.2–0.5 s. A reconnect costs this every time, since neither path resumes.

## Failures seen

- Gemini closed every session with `provider_closed` (1007) while `output_modalities` was `["text"]`. Fixed by requesting audio and discarding it.
- One HTTP 503 at connect for Gemini during probing.
- Wrong targets for gpt: Export clicked in the gap at (580, 110), Search clicked just above the field at (480, 190), and one Share correction missed.
- Gemini recognition outliers: 7.0 s and 4.8 s p95 in the click conditions.
- No socket errors or server `error` events during the 60 measured sessions.

## Raw traces

`crates/fd-daemon/fixtures/live/*.jsonl` hold the `BenchEvent` traces for the four model × frame-rate runs. They have no audio, pixels, transcripts, tool arguments or credentials. `crates/fd-daemon/fixtures/realtime/gemini_click_session.tsv` is one recorded Gemini session used by the offline tests. Its final cost line was rebuilt from the trace, because raw logging did not yet cover events read after close.
