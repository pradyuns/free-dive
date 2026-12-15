# free-dive

Open-source, model-agnostic voice + vision desktop assistant (macOS first, portable Rust core for future Windows support).

**Voice in, visual feedback out.** You speak commands. Free Dive shows text, drawings and checklists and performs authorized actions. There is no text-to-speech or audio playback. A realtime model can understand your microphone directly. A vision model can instead receive a transcript from a separate recognizer.

This repository is a scaffold. The Rust tests exercise action policy, approval and model tools against a mock driver. The Swift package includes a panel factory and coordinate checks. Live capture, pixel redaction, physical approval, input injection and model connections are planned. See [the architecture](ARCHITECTURE.md) and [the feasibility tests](PLAN.md).

## Workspace Layout

```text
free-dive/
├── Cargo.toml                 # Portable Rust core workspace
├── LICENSE-MIT / LICENSE-APACHE
├── ARCHITECTURE.md            # Runtime boundary, safety model, provider constraints, targets
├── PLAN.md                    # Milestone 0 feasibility spike -> Milestones 1-4 & 2-track split
├── crates/
│   ├── fd-protocol/           # Typed geometry, InkCommand vs. HostUiCommand, OsDriver trait
│   ├── fd-safety/             # Exhaustive fail-closed step classifier, opaque mask rules, input ledger
│   ├── fd-memory/             # Byte- and count-bounded hot/warm/vault memory buffers
│   ├── fd-audio/              # 4-frame VAD persistence gate & contiguous deictic dwell resolver
│   ├── fd-executor/           # Step authorization and one-use confirmation state
│   ├── fd-models/             # Adapter contracts, bounded vector/ink tool schemas & decoders
│   ├── fd-driver-mock/        # Controllable headless OsDriver for deterministic safety tests
│   └── fd-daemon/             # Headless mock smoke runner
├── macos/                     # Native macOS SwiftPM host (panel factory, coordinate transforms)
└── ui/overlay/                # Strict-CSP, zero-innerHTML vector & checklist ink renderer
```

## Quickstart (macOS)

```bash
# 1. Run portable Rust unit tests and headless mock smoke check
cargo test --workspace
cargo run -p fd-daemon

# 2. Check the overlay renderer with Node 22.7+
node --test ui/overlay/overlay.test.mjs

# 3. Build and test the macOS Swift package (works with CommandLineTools or Xcode)
swift build --package-path macos
swift run --package-path macos FreeDiveMacCoreTests
swift run --package-path macos FreeDiveMacHost --smoke-check
```

## License

Dual-licensed under [MIT](./LICENSE-MIT) or [Apache-2.0](./LICENSE-APACHE), at your option.
