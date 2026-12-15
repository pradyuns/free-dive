# Synthetic Mac input probe

CHA-8 checks two independent pieces of the Mac workflow. The offscreen test exercises the final-action gate on the forms. The process-local event tap measures interruption and tag propagation. Neither mode can submit a real form. No microphone, model or network is involved.

## Reproduce

From the repository root on macOS with a logged-in desktop, build the fixture and run the offscreen test.

```sh
swift build --package-path macos --product FreeDiveBench
bench="$(swift build --package-path macos --show-bin-path)/FreeDiveBench"
python3 macos/Tests/input.py "$bench"
```

The test reads JSON lines from `--input-check` and checks the final content, prompts, completions and cancellations. A refused prompt emits `approvalRejected` with a reason of `pending`, `yielded`, `paused`, `cancelled` or `dragging`. Only `pending` indicates a duplicate request. The ordinary benchmark keeps accepting simulated commitments directly so the external runner can still detect unauthorized actions.

Use the following commands separately for local event delivery. These require existing event listening and posting permissions. Only the manual command brings the fixture to the foreground.

```sh
"$bench" --input-live
"$bench" --input-manual
```

1. The live command uses tagged input for both the synthetic drag and a distinct scripted interruption.
2. The manual command asks you to move the pointer inside the synthetic window, stop moving and press Escape. Wait for each prompt. It exits on unexpected input or after about 20 seconds without a response per gesture.
3. Both commands post only to the probe's PID. A listen-only tap on that PID checks move, mouse down, drag, mouse up, scroll, key down and key up. A missing tag, disabled tap, unavailable permission or missing cleanup fails the check. There is no system-wide injection fallback.

## Expected behavior

| Signal | Outcome |
| --- | --- |
| Jitter or intentional pointing outside a drag | Continue. Outside a drag, the probe starts a new movement baseline every 250 ms and when the user points for guidance. Displacement over 18 pt within a sample window triggers yield. During a drag the original anchor stays fixed. |
| Deliberate movement, conflicting key, click or scroll during a drag | Yield, discard approval, stop subsequent waypoints and release once. Each further input restarts a 300 ms quiet period. Only reversible work can resume, and the matching window, target, revision and intent must be observed after that period. |
| Simulated “wait” | Pause with the draft intact. Resumption also needs an explicit request. |
| Escape or simulated “stop” | Cancel. No automatic restart or approval reuse. |
| Preparation and review | No prompt. Test email, message, order and deletion by button and keyboard. |
| Final commitment | Stop for one prompt. Duplicate activation cannot queue a second prompt. A changed field, takeover, cancellation, lost focus or expiration invalidates the pending request. |

The test reuses `ApprovalInput.acceptsTab`. The timing thresholds are experimental. There is no quiet-period delay on uninterrupted work. Losing key-window focus clears the approval immediately. After 10 seconds, a Tab cannot approve the old request and the next activation can request a new one without a prior Tab. A held Tab requires a verified release and a fresh key down. Only the **offscreen test** supplies simulated positive physical evidence. The tap treats unknown input as a possible reason to stop and never as proof of approval. Without reliable provenance the host must decline automatic dispatch and let the operator complete the action manually.

## What the numbers cover

`receiptToLastPostNS` starts at the tap callback for the event that triggers interruption and ends as the process-local mouse-up post returns. The probe separately verifies that the event arrives exactly once and no later tagged waypoint follows. This excludes hardware delivery, any movement before the threshold, visual response and scheduling in another application.

Run `python3 macos/Tests/input_latency.py "$bench"` for ten scripted runs. The script reports the median and nearest-rank p95 (the maximum for ten samples) for each signal. Local debug run on macOS 26.4.1, with tagged events observed in all seven categories.

| Input | N | Median | Exploratory p95 |
| --- | ---: | ---: | ---: |
| Scripted movement | 10 | 14.229 µs | 20.333 µs |
| Scripted Escape | 10 | 8.959 µs | 12.958 µs |

The earlier separate operator run measured 13.458 µs for movement and 49.125 µs for Escape, one sample each. The observer cannot independently authenticate hardware origin. Deterministic offscreen checks cover a minute of slow drift, a deliberate movement burst, continued input while yielded and mismatched observation evidence. These small samples establish a local test path only. Global HID-to-session delivery, physical approval authentication, a production confirmation panel and speech recognition remain unverified.
