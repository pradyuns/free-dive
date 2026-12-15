# Offline listening bridge

Run from the repository root on macOS 14+ with Swift 6, a native Rust
toolchain and the locked Cargo dependencies already cached.

```sh
macos/Integration/ListeningBridge/run.sh
```

The runner builds the local FreeDiveMacCore Listening*.swift sources as a
temporary module, imports the shared C header and links the real fd-core
mock static library. Swift warnings fail the build. Cargo runs offline.
If the session is still on another branch, point LISTENING_SOURCES at an
absolute directory containing its exported Listening*.swift files.

To use the adapter, compile MockListeningSink.swift with FreeDiveMacCore,
the same bridging header and static library. Pass a fresh
`try MockListeningSink(generation: generation)` as the session sink for
each nonzero generation. ListeningSession owns scheduling and stop.
The sink serializes sends, borrows PCM only during the C call and lets
cancel bypass the delivery lock. Close waits for delivery and cancellation
before retiring the handle once. An in-flight sample may already have been
accepted by Rust when cancellation arrives.

The check feeds split synthetic PCM and a stationary pointer on one clock.
It probes Rust's per-stream timestamps, checks invalid inputs and error
propagation, races teardown, and blocks the worker to verify that stop
and permission loss discard queued samples. Initial denial skips capture.
Pre-session PCM fails the clock check. Missing callbacks at startup or after
silent PCM trigger a discontinuity at 320 ms since enable or last arrival.
A separate callback arrives 320 ms after the previous one with contiguous sample
stamps and no intervening poll, so only the arrival watchdog can stop it.
Before close, the check calls the C mock directly to verify cancellation
independently of the Swift sink's local flag.

With BRIDGE_CHECKS, a one-shot gate parks PCM after admission, just before
entering Rust. Cancel must return while parked, close must encounter the
held worker lock, and the resumed Rust call must report FD_CANCELLED.
A check before freeing the handle fails if PCM has not returned. Timeouts
bound stalled checks. The gate does not pause execution inside Rust.

The mock validates packet length and timestamps but does not inspect PCM
content or record coordinates. This check exercises no signed app, real
permissions, devices, production effects, pending approvals or providers.
It cannot establish live timing, capture quality or approval invalidation.
