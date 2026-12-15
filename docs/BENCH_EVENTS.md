# Benchmark events

The benchmark runner (`crates/fd-daemon/src/bench.rs`) reads and writes JSON Lines: one event per line. The native bridge emits the same records for live Mac runs, and the runner summarizes them with no other changes.

```json
{"run_id":"fx-1","seed":7,"task":"approval","step":1,"attempt":0,"frame_id":11,"t_ns":450000000,"event":{"type":"tool_validated","action":"click"}}
```

| Field | Type | Meaning |
|---|---|---|
| `run_id` | string | One spoken command. |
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
| `tool_validated` | `action` | Complete tool call passed validation. `action` is the `ActionStep` kind only, such as `click` or `type_text`. |
| `approval_requested` | | Native approval prompt shown. |
| `approval_resolved` | `approved` (bool) | Person answered the prompt. |
| `dispatched` | | Authorized input sent to the host. |
| `effect_observed` | | Expected change seen. Stops the step timer. |
| `step_failed` | `reason` | Attempt ended. `reason` uses the `AbortReason` encoding, such as `"unexpected_window_change"`. |
| `handoff` | | Person took over the step manually. |
| `prefill_sent` | | Speculative prefix warm-up sent at speech onset. Its output is discarded and never becomes an action. |
| `prefix_stale` | | The frame or session changed after warm-up, so the warmed prefix was rejected and a full request was sent. |
| `usage` | `call`, `input_tokens`, `output_tokens`, `cache_write_tokens`, `cache_read_tokens`, `cost_micro_usd` | One provider call. `call` is `warm`, `complete` or `stt`. Token and cost fields are integers or null. Null means the provider did not report it, and the report shows it as unknown. Cost is integer micro-USD. |
| `transcript_final` | `ref_words`, `word_errors`, `false_trigger` (bool) | Recognizer returned its final transcript. Holds word counts only, never the text. `false_trigger` marks a transcript for audio that held no command. |

The prefill benchmark (`crates/fd-daemon/src/prefill.rs`) adds these four types. `bench::summarize` ignores them, and `fd-daemon prefill report` turns them into cache-hit, wasted-call, cost and recognition summaries.

## What the report counts

- Step 0 is reported as **first action**. Every other step is reported as **later steps**.
- Each milestone (`first_token`, `tool_validated`, `dispatched`, `effect_observed`) gets N, median and a nearest-rank p95. Treat p95 as exploratory at small N.
- A latency is measured from the step's start to the last occurrence of that milestone. It includes retries.
- Time between `approval_requested` and `approval_resolved` is human wait. It is subtracted from every latency and reported as its own total.
- Latency samples come only from steps that reach `effect_observed` without a `handoff`.
- A first-try success has no retries. Retries are the highest `attempt` in each step, summed. Prompts count `approval_requested` events. Handoffs count steps that contain a `handoff`.

## Never logged

Events have no field for audio, pixels, transcripts, typed text or coordinates, and any such field is rejected on input. Record raw media only in separate opt-in fixtures, never in this stream.
