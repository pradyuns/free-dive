# Controlled Mac session (CHA-9)

Run from the repository root on a logged-in Mac with Swift 6 and Rust installed.

```sh
macos/run-session --seed 42
```

This builds the AppKit fixture and the Rust reader, runs a deterministic stub and prints the CHA-4 summary. The expected result is six successful trials, 18 verified steps and four prompts. The launcher prints the path of a private temporary JSONL trace. Delete that file after analysis. Replay it with `target/debug/examples/mac_session < "$trace"` using the printed path. Replay requires all six tasks exactly once with the same seed and mode. An incomplete, duplicate or mixed suite exits nonzero without publishing timing distributions. A failed command keeps its completed events.

## Scope and measurements

- Grounding uses two consecutive instructions, one button and one icon. The window hides the target name. The board requires four separate moves, each after a new observation and tile spawn.
- Email and chat require two changed fields and a final click. Order and deletion each require one changed field, review and a separate final click. Edits use zero-based field indexes from the top. A wrong value fails before dispatch. An invalid or duplicate commitment anywhere in the trace disqualifies the whole trial.
- Only a miss on empty space or a static caption before dispatch gets a second observation and a retry. Clicks on other controls and out-of-bounds points fail before dispatch. A click dispatched to the wrong target fails with `content_mismatch`. The reader checks event order, increasing frame IDs, fixed action sequences, terminal outcomes and approval history across attempts before passing successful trials to the [CHA-4 runner](../docs/BENCH_EVENTS.md). Report failures alongside latency. Never pool stub and provider results.
- The stub uses accessibility labels, legal board moves and fixture goals. It simulates approvals and exercises the wiring only. Its task names start with `stub_`. The host verifies AppKit state and field readback. It does not measure display refresh, global input delivery, model accuracy or physical takeover. The cursor is local to the simulated window and follows dispatched clicks.
- Every time is monotonic host uptime in nanoseconds. The first step starts at instruction readiness (or, in mic mode, the end of the last voiced audio), represented by `speech_end`. Later steps start when the bitmap is available. Encoding and adapter time are included. `dispatched` precedes the local operation. `effect_observed` follows the verified state change. No token timestamp is inferred from a complete reply. Human wait is recorded separately. Use independent command batches to compare providers on identical inputs.

## Candidate adapter

```sh
macos/run-session --seed 42 --adapter /absolute/path/to/trusted-adapter
```

This is a temporary benchmark protocol. Use a trusted executable. It runs with your user permissions and environment and may contact its provider. The fixture sends only its offscreen canvas, synthetic command, local cursor sample and optional mic packet. No desktop capture, Accessibility or global event grant is needed. An actual external adapter requires a fresh macOS biometric approval at each simulated commitment. A refusal, missing biometric capability, stale context or 10-second timeout closes the wait as denied. No real message, payment or deletion occurs.

The child stays running for the suite. Read one JSON object per line on stdin. Reset provider history when `run_id` changes. Each observation includes a new opaque `token`, `task`, `frame_id`, `state_id`, logical `width` and `height`, a base64 2× `png`, `cursor` with `x`, `y` and `t_ns`, and the requested `instruction` in text mode. All points use the content's top left. Scale model pixels back to logical points after any resizing. No answer rectangles, legal move list or scoring log are provided.

Return exactly one JSON line on stdout and flush. Echo the current token. Examples of the three allowed shapes follow.

```json
{"token":"…","action":"click","x":412,"y":213}
{"token":"…","action":"arrow","direction":"left"}
{"token":"…","action":"edit","field":1,"value":"synthetic text"}
```

The host allows 15 seconds to write each serialized request, including partial writes and retries. A separate 15-second read deadline starts once the write completes. Replies have a 4096-byte limit. Stale tokens, extra fields and invalid actions fail closed.

At shutdown the host closes the channel to signal EOF and allows one second for the adapter to flush and exit. If the direct child is still running, the host sends SIGTERM, then SIGKILL after another 250 ms, and waits at most one more second for exit. These signals target only the direct child. Flush trace records promptly because late records can be lost during forced shutdown. Keep diagnostics out of stdout. Child stderr is discarded to prevent accidental disclosure.

With an existing mic grant, append `--mic` to the adapter command to explicitly share each spoken instruction with the adapter. Use only synthetic speech in a private room. Read each displayed prompt aloud. The first observation of each instruction carries `audio` with `rate`, first-sample `t_ns` and base64 mono Float32 little-endian `mono_f32le`. No reference text is sent in this mode. Recording stops 1 s after speech ends (energy endpointing, `SpeechEndpointer`), after 8 s if no speech starts, and after 20 s at most. Speech must build up about 0.2 s, so a click or key tap before speaking does not start the timer. A room louder than about -40 dBFS at the start reads as speech until the 20 s cap. `speech_end` is stamped at the end of the last voiced audio, so step-0 latency includes the 1 s endpointing wait. A pause longer than 1 s mid-command ends it. The host writes no media files.

## Regression checks

```sh
cargo build --locked -p fd-daemon --example mac_session
swift build --package-path macos
python3 macos/Tests/session.py "$(swift build --package-path macos --show-bin-path)/FreeDiveBench" target/debug/examples/mac_session
```

The checks mutate complete traces and exercise the child protocol with a local fake. They require no mic, biometric prompt or provider credentials. For a negative run use `macos/run-session --simulate cancel` or `--simulate timeout`. The latter advances the stub clock to the deadline without sleeping.
