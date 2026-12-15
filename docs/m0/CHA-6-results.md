# CHA-6: direct mic input with OpenAI Realtime and Gemini Live

Runs from 2026-12-14 through OpenRouter's realtime WebSocket, which is in public alpha. **Every latency below includes the OpenRouter hop**: client → OpenRouter → provider. These are not direct-provider numbers. N is small and p95 is exploratory.

**Review correction (PR #7).** The committed timing and cost figures reproduce from the traces. Three things they cannot support are now marked **unavailable until rerun**:

- **Correction / interruption comparison.** The traced runs started the correction when the first reply's `response.created` arrived. That made the test provider-dependent: Gemini sends `response.created` together with the complete call (0.18 ms apart in the recorded session), so its first call was finished before any correction audio existed. The harness now starts every correction 1000 ms after the first command's speech ends, logs the actual onset, and treats a first-command call in a completed reply as executed.
- **Frame age.** The traces credit the newest frame sent before `response.created` arrived, which may be newer than anything the model used. In 28 of 30 Gemini runs (16 of 30 gpt) that frame was sent more than 500 ms after speech ended. Only a lower bound is available, and it is not comparable across providers.
- **Click correctness.** The traced runs scored the first click in a burst. The scorer now requires exactly one left single click on the target, in a response with exactly one call. The traces record neither button, click count, extra steps nor extra calls, so the "Correct" and "Effect" columns are upper bounds under the old rule.

**Second review round (PR #7).** The scorer now also:

- **Attributes each reply to an input turn.** A reply belongs to the turns whose end of speech (`input_audio_buffer.speech_stopped`) arrived since the previous reply. Each turn is placed by its `audio_end_ms`, its end in the input audio, against the correction's onset on the same clock. A reply created after the onset whose turn cannot be placed is `ambiguous_turn`: inconclusive, never guessed. gpt reports `audio_end_ms` and `item_id`. Gemini via OpenRouter sends both as `null`, and its end of speech arrives together with its reply. So a Gemini reply created after the correction starts is inconclusive.
- **Acts only on completed replies.** A reply whose `response.done` status is `cancelled`, `incomplete` or `failed` is `not_completed`. It is never dispatched, never credited, and never counted as a stale first-command call.
- **Counts every actionable reply.** A completed reply with a call after the scored one is `extra_action` and revokes the success. The trial waits for open replies to end. One still open when the session closes is `response_open`: no success and unknown cost.
- **Treats OpenRouter's cumulative cost as final only if it arrived with no reply open and none created after it.** Otherwise the cost falls back to token usage, or is unknown.

None of the committed figures changed: re-summarizing the four traces gives identical output apart from the new counters, which are all 0. The uncommitted raw provider logs from the same runs back this up. Every click session had exactly one reply, with status `completed` and one call, and no session left a reply open.

Reproduce with `OPENROUTER_API_KEY=… cargo run -p fd-daemon -- realtime --trials 2 --frame-ms 1000` (and `--trials 1 --frame-ms 333`). Each run prints a batch ID, prefixes every `run_id` with it, and writes `<model>-<batch>.jsonl`. Re-summarize the committed traces offline with `cargo run -p fd-daemon -- realtime summarize crates/fd-daemon/fixtures/live/<file>.jsonl`.

For a separate experiment on a stateful connection, add `--suppress-identical`. The default sends every frame at a 1000 ms interval. Use a positive integer for `--frame-ms`. The experiment sends the first image and every change, skipping at most two consecutive identical ticks before refreshing. At 333 ms per tick that is a nominal 999 ms between static images. Audio continues every 20 ms. Only successful image sends count toward frame age and frame totals. Batch IDs, run IDs and output filenames include `suppress-identical-refresh3-<interval>ms` for this mode. The fixture is static and cannot establish dynamic desktop accuracy or a latency improvement.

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
- **Click cases** (5): Save, Export, open the settings, search field, Share. The current scorer acts on a response's calls when the response ends. It counts a call correct only if the response ended with status `completed`, holds exactly one call, that call is exactly one left single click, the click lands inside the requested control's rectangle, and no other completed reply in the trial carries a call. The traced runs used the older rule: the first click in the first call.
- **Correction cases** (5): a command, then a correction such as "No, click Cancel instead". The current harness starts the correction 1000 ms after the first command's speech ends, for every provider, and logs `correction_started`. A first-command call in a reply that completed ends the trial as a failure, because a live client would have dispatched it: `before_correction` if it completed before the onset, `during_correction` if after. A reply counts as the first command's only if it was created before the onset, or its turn ended before the onset: its end-of-speech event arrived before the onset, or its `audio_end_ms` falls before it. A reply created after the onset whose turn cannot be placed this way ends the trial as `ambiguous_turn` (inconclusive). The traced runs instead started the correction when the first `response.created` arrived. They scored the first-command call as `before_correction` and kept waiting for the correction. Timings use the correction.
- **Dispatch and effect**: a correct call is authorized and dispatched through `BurstExecutor` and `MockOsDriver`. There is no real desktop. In the traces, `effect_observed` equals `tool_validated` plus microseconds. The current scorer dispatches at `response.done`, so new runs also include the wait from the complete call to the end of the response.

## Capability matrix

| Capability | gpt-realtime-2.1 | gemini-3.8-live |
|---|---|---|
| Text output, no audio | Yes. 0 audio tokens across 30 sessions | **Unavailable via OpenRouter**: text-only closes the session (1007). Audio was requested, but 0 audio deltas arrived in 30 sessions because every reply was a tool call. Nothing was played |
| Tool calls | Yes. Arguments stream as deltas | Yes. The whole call arrives at turn end, with no deltas |
| Image cadence | 1 fps and 3 fps accepted, no errors | 1 fps and 3 fps accepted, no errors |
| `speech_started` (needed for client barge-in) | Yes | **Not sent** |
| Server interruption of a reply | Observed. 15/15 first replies cancelled. The correction started at `response.created`, before gpt's call completed. Not a comparison: see Gemini | **Untested.** In 15/15 correction runs the first call was complete before any correction audio was sent, because the correction began at `response.created`, which Gemini sends with the call. The test gave it no chance to cancel. OpenRouter's model page lists "Cancel a reply: No". Comparison unavailable until rerun |
| Context compression | `truncation: auto` echoed (OpenAI's own). Not exercised by these short sessions | Sliding-window compression **unavailable via OpenRouter** |
| Reconnection / resumption | No resume. A reconnect opens a new session (setup below) and must resend context | Session resumption **unavailable via OpenRouter**. A reconnect opens a new session |
| Usage reporting | Per-response tokens. OpenRouter's `openrouter.session.cost` matched token pricing within 1 micro-USD in all 30 sessions | `usage: null`. Only OpenRouter's cumulative `openrouter.session.cost`, sent after each reply and at close |
| Click coordinates (first click) | Logical points, as declared | **Thousandths of the screen** in 26/30 runs, even when told "x from 0 to 960 and y from 0 to 540, not normalized" |

## Results

From the end of the final command's speech. `tool call*` and `first token*` count every complete call, right target or not. `Correct` and `effect` use the old first-click rule (see the review correction above), so they are upper bounds. Exactly-one-left-single-click correctness is unavailable until rerun. Setup runs from the connection attempt to `session.updated`.

Frame age is **unavailable until rerun**: the traces do not show which frame the model used. `realtime summarize` still prints `frame_age_lb`, a lower bound from sending the newest frame before `response.created` to the validated call. That bound is skewed by when each provider sends `response.created`, so it does not compare providers.

Both live and replayed summaries label `frame_mode` from the run IDs. All untagged run IDs, including legacy traces, are assumed to be `frame_mode=every-tick`. This label describes the send policy and does not confirm that every scheduled frame reached the provider. Empty summaries show `unknown`. With `suppress-identical-refresh3`, `frame_age_lb` grows between refreshes even when every pixel is unchanged. A larger bound can simply reflect fewer sends. Compare this metric only within the same provider, frame mode and tick interval. Split `mixed` summaries by mode first.

Correction rows: `Correct` and `Effect` are unavailable until rerun, because the correction's onset was provider-dependent. Their latencies are reproduced as recorded, but they are not a provider comparison. The correction started when each provider's first reply began. The traces do not record that time; the click runs put it near 0.7 s after speech end for gpt (its recognition time) and 1.7–1.9 s for Gemini.

### 1 frame per second (N = 10 per row)

| Model, condition | Correct (old rule, at most) | Recognition | First token* | Tool call* | Effect (n) | Setup |
|---|---|---|---|---|---|---|
| gpt, click | 9/10 | 715 / 775 | 1429 / 2520 | 2333 / 2900 | 2331 / 2900 (9) | 3985 / 6553 |
| gpt, correction | unavailable | 727 / 1445 | 2064 / 2681 | 2622 / 3136 | unavailable | 3722 / 4303 |
| gemini, click | 2/10 (+8 thousandths) | 1878 / 6964 | 1879 / 6964 | 1879 / 6964 | 4511 / 6964 (2) | 2902 / 4761 |
| gemini, correction | unavailable | 1655 / 2388 | 1655 / 2391 | 1655 / 2391 | unavailable | 3063 / 4016 |

Median / p95 in ms.

### 3 frames per second (N = 5 per row)

| Model, condition | Correct (old rule, at most) | Recognition | First token* | Tool call* | Effect (n) | Setup |
|---|---|---|---|---|---|---|
| gpt, click | 4/5 | 722 / 795 | 1627 / 2204 | 2396 / 2923 | 2364 / 2923 (4) | 3782 / 4716 |
| gpt, correction | unavailable | 722 / 756 | 2389 / 3511 | 2692 / 3701 | unavailable | 3629 / 4235 |
| gemini, click | 1/5 (+4 thousandths) | 1889 / 4819 | 1889 / 4819 | 1889 / 4819 | 2085 (1) | 3058 / 3846 |
| gemini, correction | unavailable | 1850 / 2642 | 1850 / 2642 | 1850 / 2642 | unavailable | 2706 / 4752 |

### Cost

The cost source is OpenRouter's reported session cost for all 60 sessions, so no traced run has an unknown cost. The current harness keeps a trial whose connection fails, marks its cost unknown rather than $0, and stops further paid trials once the spend can no longer be established. It counts OpenRouter's cumulative cost only if the cost arrived after every reply ended. A trial that closes with a reply still open has an unknown cost. For gpt it matches the per-response token usage priced at the model page rates, to within 1 micro-USD of rounding. Money is kept as integer micro-USD in the traces. Per hour is cost divided by the summed session wall time, so it reflects these short, mostly idle sessions with frames streaming. It does not estimate a continuously talking user.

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

- **gpt-realtime-2.1** follows the declared coordinates and cancelled its first reply when the correction's speech started. Its median complete call arrives 2.3–2.7 s after speech ends. About 0.7 s of that is server VAD (500 ms of silence), and about 1.5 s is generation through OpenRouter. Going from 1 fps to 3 fps raised per-session cost 15–26%. The frame-age effect is unavailable until rerun.
- **gemini-3.8-live via OpenRouter** returns end-of-speech, transcript, reply and the whole tool call within the same millisecond. So recognition, first token and tool call cannot be separated: about 1.65–1.9 s after speech ends, with outliers up to 7 s. It never sent `speech_started`. Whether it can cancel a reply is untested: in every correction run its first call was complete before any correction audio was sent, so the test gave it no chance. A rerun with the fixed 1000 ms correction delay cannot settle this through OpenRouter: Gemini's end-of-speech events carry no `audio_end_ms` or `item_id`, so a reply created after the correction starts is scored inconclusive, not credited to either command. Its first click was on target in every run once read as thousandths (26) or points (4). Button, click count and extra steps were not recorded. An adapter would need to rescale its coordinates.
- **Setup is slow on both**: 2.4–6.6 s from connect to a configured session. Nearly all of it comes before `session.created`; applying the config takes 0.2–0.5 s. A reconnect costs this every time, since neither path resumes.

## Failures seen

- Gemini closed every session with `provider_closed` (1007) while `output_modalities` was `["text"]`. Fixed by requesting audio and discarding it.
- One HTTP 503 at connect for Gemini during probing.
- Wrong targets for gpt: Export clicked in the gap at (580, 110), Search clicked just above the field at (480, 190), and one Share correction missed.
- Gemini recognition outliers: 7.0 s and 4.8 s p95 in the click conditions.
- No socket errors or server `error` events during the 60 measured sessions.

## Raw traces

`crates/fd-daemon/fixtures/live/*.jsonl` hold the `BenchEvent` traces for the four model × frame-rate runs. They have no audio, pixels, transcripts, tool arguments or credentials. Each `run_id` is prefixed with its file's frame label (`frame1000-` or `frame333-`), so the 1 fps and 3 fps traces summarize together without merging trials. No other value changed. `crates/fd-daemon/fixtures/realtime/gemini_click_session.tsv` is one recorded Gemini session used by the offline tests. Its final cost line was rebuilt from the trace, because raw logging did not yet cover events read after close.
