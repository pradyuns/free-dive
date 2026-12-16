# Free Dive

Free Dive is an open-source Mac assistant with a portable Rust core. The [local Mac app](macos/LOCAL_PILOT.md) accepts typed and spoken requests. It can create a note or a TextEdit document, scroll a connected window, switch Safari tabs and prepare an unsent email or message.

**Try it locally.** Build on macOS 14 or later with the native Rust target and Swift toolchain. Fetch dependencies once with `cargo fetch --locked`. Voice requires macOS 26, a compatible SDK and installed US English dictation.

```sh
macos/build-pilot --release
open "macos/.build/Free Dive Local.app"
```

Type **Create a note saying buy milk** and press Return. Try **Change it to buy coffee** to revise the text. **Discard** leaves Notes alone. **Create note** writes to the default Notes folder and may sync through your account.

The app uses local command rules and on-device dictation. No API key is needed. You can explicitly request a text-only navigation suggestion from OpenRouter. The separate experiments cover live models, overlays, general desktop automation and consequential actions. See the [engineering handoff](docs/MAC_HANDOFF.md) for what has been verified.

## Planned system

[Walk through a session](docs/USER_FLOW.md) · [Review the payment example](docs/USER_FLOW.md#payment-walkthrough) · [Decisions for review](docs/USER_FLOW.md#decisions-for-review)

[![Planned system showing voice input, filtered desktop context, model adapters, visual feedback and locally authorized actions](docs/system.svg)](docs/system.svg)

Follow the [mock demo](ARCHITECTURE.md#mock-demo), [capture checks](ARCHITECTURE.md#capture-decisions), [approval flow](ARCHITECTURE.md#approval-flow), [speech latency experiment](ARCHITECTURE.md#command-timing) or [implementation roadmap](PLAN.md#delivery-sequence).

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
├── macos/                     # Mac app, host and setup prototypes, integration tests and benchmarks
└── ui/overlay/                # Strict-CSP, zero-innerHTML vector & checklist ink renderer
```

## Developer checks on macOS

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

# 4. Open the local benchmark window with a repeatable layout
swift run --package-path macos FreeDiveBench --seed 42
```

See [the benchmark guide](macos/BENCHMARK.md) for replay instructions, example results and the JSON event format.

## License

Dual-licensed under [MIT](./LICENSE-MIT) or [Apache-2.0](./LICENSE-APACHE), at your option.
