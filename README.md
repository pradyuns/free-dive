# free-dive

Open-source, model-agnostic voice + vision desktop assistant (macOS first, portable Rust core for future Windows support).

- **Model freedom (no local VLM weights required):** Bring hosted realtime WebSockets (**Adapter A**: OpenAI Realtime API, Gemini Live API) or high-FPS vision endpoints paired with streaming STT (**Adapter B**: Anthropic Claude, xAI Grok, or self-hosted/cloud `vLLM` / `SGLang` / Fireworks / Together endpoints running `Qwen3-VL` / `UI-TARS`).
- **On-device redaction before upload:** `free-dive` omits its own overlay panels via `ScreenCaptureKit` `SCContentFilter` and paints opaque blackout masks over password vaults, banking tabs, notification toasts, and secure fields in capture-buffer pixels before frames leave your Mac.
- **Fail-closed, auditable action policy:** Every step — clicks, shortcuts (`Cmd+Enter`), typed text, and drags — passes through a synchronous fail-closed classifier. Sensitive actions halt at a native AppKit confirmation panel resolved only by physical local input (never by voice or model calls).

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
│   ├── fd-audio/              # 3-frame VAD persistence gate & contiguous deictic dwell resolver
│   ├── fd-executor/           # Step-by-step authorizer dispatching into the native host queue
│   ├── fd-models/             # Adapter contracts, bounded vector/ink tool schemas & decoders
│   ├── fd-driver-mock/        # Controllable headless OsDriver for deterministic safety tests
│   └── fd-daemon/             # Headless mock smoke runner
├── macos/                     # Native macOS SwiftPM host (panels, coordinate transforms, AX/event tags)
└── ui/overlay/                # Strict-CSP, zero-innerHTML vector & checklist ink renderer
```

## Quickstart (macOS)

```bash
# 1. Run portable Rust unit tests and headless mock smoke check
cargo test --workspace
cargo run -p fd-daemon

# 2. Build and test the macOS Swift package (works with CommandLineTools or Xcode)
swift build --package-path macos
swift run --package-path macos FreeDiveMacCoreTests
swift run --package-path macos FreeDiveMacHost --smoke-check
```

## License

Dual-licensed under [MIT](./LICENSE-MIT) or [Apache-2.0](./LICENSE-APACHE), at your option.
