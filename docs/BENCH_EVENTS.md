# Benchmark events

The benchmark runner (`crates/fd-daemon/src/bench.rs`) reads and writes JSON Lines: one event per line. The native bridge emits the same records for live Mac runs, and the runner summarizes them with no other changes.

```json
{"run_id":"fx-1","seed":7,"task":"approval","step":1,"attempt":0,"frame_id":11,"t_ns":450000000,"event":{"type":"tool_validated","action":"click"}}
```

| Field | Type | Meaning |
|---|---|---|
| `run_id` | string | One spoken command. Unique across batches, even when seeds repeat: runners start it with a per-invocation batch ID, and `fd-daemon prefill report` refuses a `run_id` that appears in more than one file. |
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
| `step_failed` | `reason` | Attempt ended. `reason` is one closed code with no payload: `physical_mouse_takeover`, `physical_key_interrupt`, `vad_barge_in`, `escape_pressed`, `unexpected_window_change`, `confirmation_required`, `safety_blocked`, `target_miss`, `unchanged_board`, `content_mismatch`, `invalid_tool_call` (the response was not exactly one valid tool call for the step) or `incomplete_response` (the provider call failed, or ended with no stop or finish reason). |
| `handoff` | | Person took over the step manually. |
| `prefill_sent` | | Speculative prefix warm-up sent at speech onset. Its output is discarded and never becomes an action. |
| `prefix_stale` | | The frame or session changed after warm-up, so the warmed prefix was rejected and a full request was sent. |
| `prefill_done` | | The warm-up call returned, with or without usage. Its `t_ns` is when it returned, so with `prefill_sent` it gives the warm-up's real duration. |
| `prefix_ready` | `ready` (bool) | Stamped at the moment the step-0 completion was sent. `ready` is true only if the warm-up had already returned. A completion sent while the warm-up was still running is **overlapped**. |
| `usage` | `call`, `input_tokens`, `output_tokens`, `cache_write_tokens`, `cache_read_tokens`, `cost_micro_usd` | One provider call. `call` is `warm`, `complete` or `stt`; any other value is rejected. Token and cost fields are integers or null. Null means the provider did not report it, and the report shows it as unknown. Cost is integer micro-USD. A call that failed or ended before final usage arrived is still recorded, with null cost. |
| `transcript_final` | `ref_words`, `word_errors`, `false_trigger` (bool) | Recognizer returned its final transcript. Holds word counts only, never the text. `false_trigger` marks a transcript for audio that held no command. |

The prefill benchmark (`crates/fd-daemon/src/prefill.rs`) adds the last six types. `bench::summarize` ignores them, and `fd-daemon prefill report` turns them into cache-hit, wasted-call, cost and recognition summaries.

- A vision step succeeds only if the stream ended with a stop or finish reason and held exactly one tool call: one `execute_action_burst` with one left single-click on the target. Anything else ends the attempt with `step_failed`.
- The live runner stops sending paid requests once known spend passes its cap or any recorded call has a null cost. The partial trace is written either way.
- Each vision task is reported in two strata that are never pooled: the paired cases, and the stale stress case, in which the frame changes before speech ends in every condition. The stratum comes from `seed`, which is the trial number.
- Overlapped runs are counted on their own and are never counted as eligible or confirmed cache hits. For traces with no `prefix_ready` record, overlap is reported as unknown.
- A stop or finish reason counts only if the response finished normally: `tool_use`, `end_turn` or `stop_sequence` from Anthropic, `tool_calls` or `stop` from OpenRouter. A truncated or filtered response, such as `max_tokens`, `length` or `content_filter`, ends the attempt with `step_failed` (`incomplete_response`), even when its first click parses.
- The budget is checked again before a vision trial's later step, once the warm-up's cost is known.
- A transcription reply counts only if it is an HTTP success with a `text` string. Anything else records `step_failed` (`incomplete_response`) and a `usage` event, and no `transcript_final`.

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
