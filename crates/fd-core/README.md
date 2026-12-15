# Swift ↔ Rust contract probe · draft v1

Run `crates/fd-core/tests/run.sh` from a Mac checkout. It builds the workspace's
`libfd_core.a`, imports [the C header](include/fd_core.h) into Swift and runs
[the vectors](tests/roundtrip.swift) against the Rust executor and MockOsDriver.
No TCC permissions, real input, API keys or model calls are involved.

This is a proposed subset for joint review before CHA-13. The mock symbols are
deliberately separate from any future production entry points. The signed app
does not link this probe. Existing fd-protocol types and semantics are unchanged.

## Ownership and execution

- Pass version 1 and a nonzero host policy generation to open. A null result
  rejects the handshake. Do not call other functions on a failed handle.
  Each handle belongs to one selected mock window and one host session.
- All calls except cancel run on one serial worker. Never call on the main
  thread or an audio render callback. Pointers must be valid, aligned and
  readable for the specified lengths until return. The core retains no
  buffers, callback or Swift object. Keep the Swift callback context alive
  through the call. Do not throw, unwind or release the handle in the callback.
- The probe calls the decision function synchronously at most once. It must
  return immediately. Only host code supplies this function. The nonce
  remains inside the executor. Only FD_APPROVE means yes. Null or any other
  result denies. No real approval UI should wait inside this callback.
- On interruption, scope loss, policy change or session end, immediately call
  cancel from any thread, including during a decision. Cancellation is terminal.
  It cannot undo an action already dispatched. Join all callers, including
  cancellation sources, then close exactly once. Start a new generation on
  explicit restart and discard all work associated with the old handle.

## Inputs and results

| Input | v1 probe contract |
| --- | --- |
| Time | Monotonic capture nanoseconds on the same clock. Strict increase within each stream. Each PCM timestamp marks the capture time of the first sample in the buffer. |
| Frame | Pre-masked overview JPEG, 4 bytes to 8 MiB. The probe checks markers only. Host owns redaction. Use strictly increasing IDs from 1 through UINT64_MAX − 1. A newer invalid frame revokes the prior observation and consumes its own ID. Recover with a higher ID and a timestamp newer than the last accepted frame. |
| Window | Mock PID 999, window 101, top-left logical bounds [0,1512) × [0,982). A different owner or window or newer policy frame cancels this session. |
| PCM | Exactly 320 signed native-endian int16 samples, mono at 16 kHz. Only envelope and ordering checked. |
| Pointer | Finite global logical coordinates. The host excludes synthetic samples. |
| Tool | 1–4096 UTF-8 JSON bytes. One left single-click per frame. Host supplies generation and observed frame ID separately. Reject extra fields even inside the point. The mock treats the entire display as one Send button. |
| Effect | Mock Send, revision 1. Callback receives trusted generation, frame, window and revision. A matching tool attempt consumes the frame even on denial or parse failure. |

For the active generation and window, frame ID UINT64_MAX signals exhaustion.
It returns FD_CANCELLED even with a stale timestamp or malformed JPEG. Close
after joining callers and explicitly restart with a new generation. Never wrap IDs.

FD_OK on a tool means exactly one mock injection. It cannot establish an
observed external effect. FD_INVALID rejects malformed input, FD_STALE rejects
expired evidence, FD_DENIED refuses a commitment, FD_CANCELLED stops the
session, FD_BUSY rejects overlapping use and FD_INTERNAL indicates a broken
invariant. Never automatically resubmit a failed tool. No status echoes input.

## Open for joint review

Before live use, show a trusted target and action summary to the user. The
mock FDEffect alone cannot identify what the user would approve. Dismiss any
pending confirmation on every exit, including cancellation and errors after
presentation. Dropping the per-call mock driver only discards mock state.

CHA-10 must inform live payloads and pacing. Design nonblocking host decisions
with expiry, real window groups and target evidence, dual-resolution masked
frames, provider event routing and bounded queues separately. The probe makes
no live performance or physical approval claims.
