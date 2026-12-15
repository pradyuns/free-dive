# Benchmark events

The benchmark runner (`crates/fd-daemon/src/bench.rs`) reads and writes JSON Lines: one event per line. The native bridge emits the same records for live Mac runs, and the runner summarizes them with no other changes.

```json
{"run_id":"fx-1","seed":7,"task":"approval","step":1,"attempt":0,"frame_id":11,"t_ns":450000000,"event":{"type":"tool_validated","action":"click"}}
```

| Field | Type | Meaning |
|---|---|---|
| `run_id` | string | One spoken command. Unique across batches, even when seeds repeat. |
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
| `step_failed` | `reason` | Attempt ended. `reason` is one closed code with no payload: `physical_mouse_takeover`, `physical_key_interrupt`, `vad_barge_in`, `escape_pressed`, `unexpected_window_change`, `confirmation_required`, `safety_blocked`, `target_miss`, `unchanged_board` or `content_mismatch`. |
| `handoff` | | Person took over the step manually. |

## What the report counts

- Step 0 is reported as **first action**. Every other step is reported as **later steps**.
- Each milestone (`first_token`, `tool_validated`, `dispatched`, `effect_observed`) gets N, median and a nearest-rank p95. Treat p95 as exploratory at small N.
- A latency is measured from the step's start to that milestone in the attempt that succeeded. Time spent on earlier failed attempts is included.
- Time between `approval_requested` and `approval_resolved` is human wait. It is subtracted from every latency and reported as its own total.
- Latency samples come only from steps that reach `effect_observed` without a `handoff`, in an attempt with no invalid dispatch.
- An approval belongs to its attempt and is used up by one `dispatched`. A `dispatched` after a denied or unresolved approval is an **invalid dispatch**: it is counted, and that attempt never counts as a success or a latency sample. A retry is judged on its own approvals.
- A first-try success has no retries. Retries are the highest `attempt` in each step, summed. Prompts count `approval_requested` events. Handoffs count steps that contain a `handoff`.

## Never logged

Events have no field for audio, pixels, transcripts, typed text or coordinates, and any such field is rejected on input. Record raw media only in separate opt-in fixtures, never in this stream.
