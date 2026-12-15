# Offscreen PNG comparison

From the repo root on Apple silicon with the arm64 Rust target installed, run

```sh
arch -arm64 swift build --package-path macos -c release --product FreeDiveBench
cargo build --locked --release --target aarch64-apple-darwin -p fd-daemon --example m0_adapter
python3 macos/Tests/fixture_png.py macos/.build/release/FreeDiveBench \
  target/aarch64-apple-darwin/release/examples/m0_adapter
```

Each seed (42–49) starts a fresh process. The first pair is the first encoding
of the targets image by each encoder in that process. Both share process
initialization, so the order flips by seed, task and repetition. Later pairs
include four repeats of that frame and five pairs each on the initial board
and four forms. The timer covers PNG creation only. Each pair must decode to
matching 1728 × 1132 RGB images with alpha, the same color space and identical
premultiplied sRGB RGBA bytes. Only timings, sizes and fixture labels leave the
process during this comparison.

The runner then exercises both paths through the Rust mock using separate
temporary traces. The mock always requests a left arrow. Expect a dispatch on
the board and rejected actions elsewhere. This checks transport and event
parity, not task success. Only `--session --mock-png PATH` opts the mock into
the new encoder. Normal `--adapter` sessions keep AppKit. Neither the timing
results nor the mock traces are M0 scores or evidence of live first-action latency.
