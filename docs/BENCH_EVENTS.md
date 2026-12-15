# Benchmark events

The benchmark runner (`crates/fd-daemon/src/bench.rs`) reads and writes JSON Lines: one event per line. The native bridge emits the same records for live Mac runs, and the runner summarizes them with no other changes.

```json
{"run_id":"fx-1","seed":7,"task":"approval","step":1,"attempt":0,"frame_id":11,"t_ns":450000000,"event":{"type":"tool_validated","action":"click"}}
```

| Field | Type | Meaning |
|---|---|---|
| `run_id` | string | One spoken command. Unique across batches, even when seeds repeat: each run of a benchmark prefixes it with its own batch ID and writes its own file, so traces from different runs can be summarized together. |
| `seed` | u64 | Seed that generated the task layout. |
| `task` | string | Benchmark name, such as `grounding`, `2048` or `approval`. |
| `step` | u32 | 0 is the first action. Later steps count up from 1. |
| `attempt` | u32 | 0 on the first try. A retry of the same step increments it. |
| `frame_id` | u64 or null | Frame the event refers to. Null only before any frame exists. |
| `t_ns` | u64 | Monotonic nanoseconds. Compared only within one run. |
| `event` | object | One of the types below. |

Unknown fields are rejected, both at the top level and inside `event`.

## Event types

| `type` | Extra fields | Meaning |
|---|---|---|
| `speech_end` | | Starts the timer for step 0. |
| `observed` | | Fresh observation. The first one in a step starts the timer for steps after 0. |
| `first_token` | | First model token for this step. |
| `tool_validated` | `action` | Complete tool call passed validation. `action` is one `ActionStep` kind: `move`, `click`, `drag`, `type_text`, `shortcut`, `scroll` or `wait`. Any other value is rejected. |
| `approval_requested` | | Native approval prompt shown. |
| `approval_resolved` | `approved` (bool) | Person answered the prompt. |
| `dispatched` | | Authorized input sent to the host. |
| `effect_observed` | | Expected change seen. Stops the step timer. |
| `step_failed` | `reason` | Attempt ended. `reason` is one closed code with no payload: `physical_mouse_takeover`, `physical_key_interrupt`, `vad_barge_in`, `escape_pressed`, `unexpected_window_change`, `confirmation_required`, `safety_blocked`, `target_miss`, `unchanged_board`, `content_mismatch` or `transport_error` (the provider connection failed or closed before the trial finished; events before it are kept). |
| `handoff` | | Person took over the step manually. |
| `session_ready` | | Provider session configured. Here `t_ns` counts from the connection attempt, so it is the setup time. |
| `recognized` | | Provider detected the end of speech. |
| `tool_rejected` | `reason` | Complete tool call that was not dispatched. `reason` is one of:<br>`invalid`: arguments did not decode or validate.<br>`wrong_target`: misses the requested control, or the wrong tool.<br>`mille_hit`: misses in logical points but hits when read as thousandths of the screen.<br>`not_single_click`: not exactly one left single click, because of extra steps or calls, another button, or a click count other than 1.<br>`superseded`: newer speech started while the response was open (client barge-in).<br>`before_correction`: answer to the command the person then corrected, complete before the correction's audio began. Already actionable: a live client would have dispatched it. Ends the trial.<br>`during_correction`: answer to the corrected command, complete after `correction_started` and neither cancelled nor superseded. A live client would have dispatched it. Ends the trial. |
| `response_cancelled` | | Provider cancelled a response, for example on barge-in. |
| `correction_started` | | The correction's first speech sample was sent. It starts a fixed delay after the first command's speech ends, the same for every provider. |
| `realtime_usage` | `input_text_tokens`, `input_audio_tokens`, `input_image_tokens`, `cached_input_tokens`, `output_text_tokens`, `output_audio_tokens`, `micro_usd`, `audio_out_micro_usd` (all u64) | Provider-reported tokens for one response, priced in integer micro-USD. |
| `session_cost` | `micro_usd`, `duration_ms` (u64) | Cumulative session cost reported by OpenRouter, sent after a response or at close. The last one is the session total. |
| `audio_discarded` | `ms` (u64) | Response audio received and dropped unplayed. |

The last eight types come from the realtime provider benchmark (`crates/fd-daemon/src/realtime.rs`). `bench::summarize` ignores them. `fd-daemon realtime summarize <file>` reads them for setup time, recognition, a lower bound on frame age, and cost.

Realtime cost is integer micro-USD. A run's cost is the last `session_cost`, else the sum of its `realtime_usage`. A run with neither, or with `step_failed` `transport_error`, has an **unknown** cost: the summary counts it as `unknown_cost_runs` and prints `cost=unknown`, never $0.

Realtime adds two `tool_rejected` reasons. `not_completed`: the response ended `cancelled`, `incomplete` or `failed`, so it is never dispatched or counted as a stale call. `ambiguous_turn`: the response was created after `correction_started`, and its turn's end of speech also arrived after it, with no `audio_end_ms` to say which command it answers. The run is inconclusive and ends unscored.

Realtime adds two `step_failed` codes. `extra_action`: another completed response carried a call after the one that was scored. `response_open`: a response was still open when the session closed, so the outcome is not final and the cost is unknown.

The harness writes one `session_cost` per run, when the run ends, and only if OpenRouter's last cumulative report arrived with no response open and none created after it. Otherwise the run falls back to `realtime_usage`, or its cost is unknown. Older traces may hold several `session_cost` events; the last one counts.

Realtime frame age is a lower bound. `frame_id` on a response's events is the newest frame sent before `response.created` arrived. The model may have used an older frame, never a newer one.

## What the report counts

- Step 0 is reported as **first action**. Every other step is reported as **later steps**.
- Each milestone (`first_token`, `tool_validated`, `dispatched`, `effect_observed`) gets N, median and a nearest-rank p95. Treat p95 as exploratory at small N.
- A latency is measured from the step's start to that milestone in the attempt that succeeded. Time spent on earlier failed attempts is included.
- Time between `approval_requested` and `approval_resolved` is human wait. It is subtracted from every latency and reported as its own total.
- An attempt succeeds only if it has `effect_observed`, no `step_failed`, no invalid dispatch and no unapproved effect, in any order, and no approval prompt is left open when it ends. Latency samples come only from a step's succeeded attempt, and only if the step has no `handoff`.
- In an attempt with `approval_requested`, an effect counts only after an approved approval was used by a `dispatched`. An `effect_observed` while the prompt is waiting, denied, or approved but not yet dispatched is an **unapproved effect**: it is counted and the attempt never succeeds, even with no dispatch record.
- An approval belongs to its attempt and covers exactly one `dispatched`. A `dispatched` after a denied, unresolved or already-used approval is an **invalid dispatch**: it is counted, and that attempt never counts as a success or a latency sample. An attempt with no `approval_requested` may dispatch freely. Each attempt is judged on its own events, even if attempts interleave in time.
- A first-try success has no retries. Retries are the highest `attempt` in each step, summed. Prompts count `approval_requested` events. Handoffs count steps that contain a `handoff`.

## Never logged

Events have no field for audio, pixels, transcripts, typed text or coordinates, and any such field is rejected on input. Record raw media only in separate opt-in fixtures, never in this stream.
