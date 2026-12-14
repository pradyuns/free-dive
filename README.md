# free-dive

Open-source, model-agnostic, real-time voice + live-vision desktop co-pilot (macOS first, Windows plug-in ready).

- **Zero local VLM weights:** Bring any fast remote backend — **Adapter A** (Gemini Live API / OpenAI Realtime WebSockets) or **Adapter B** (Claude, Grok, or Fireworks/Together/vLLM/SGLang Qwen3-VL / UI-TARS paired with `<150 ms` streaming STT).
- **Zero language rewrite for Windows:** 85% portable Rust engine (`crates/*`) + 15% thin native OS host (`macos/` SwiftPM today, `windows-rs` later) + shared zero-click-steal overlay canvas (`ui/overlay/`).
- **Silent desktop ink HUD:** Capture-excluded (`sharingType = .none`) 3-panel overlay with model-authored SVG drawings, pinned checklists, live scoreboards, and anchored hover-confirm pills — zero chat sidebar and zero TTS interrupting your mic.

## Workspace Layout

```text
free-dive/
├── Cargo.toml                 # Portable Rust workspace (85% of system)
├── crates/
│   ├── fd-protocol/           # Zero-IO wire contracts, geometry invariants, OsDriver trait
│   ├── fd-safety/             # Layer 0 pixel shield, Layer 1 hit-test gate, synthetic HID ledger
│   ├── fd-memory/             # 4-tier hot/warm/vault/cold memory keeping TTFT flat for hours
│   ├── fd-audio/              # 60ms persistence VAD gate & deictic cursor dwell binder
│   ├── fd-executor/           # 3-8 step speculative burst runner with <2ms hardware tripwires
│   ├── fd-models/             # Omni-WS & Vision+STT adapter contracts + desktop tool schemas
│   ├── fd-driver-mock/        # Deterministic virtual desktop driver for CI & parallel dev
│   └── fd-daemon/             # Portable runtime orchestrator
├── macos/                     # Thin native macOS host (SwiftPM: ScreenCaptureKit, 3-panel NSPanel, AX)
└── ui/overlay/                # Shared capture-invisible desktop ink HUD (WKWebView / WebView2)
```

## Quickstart (macOS)

```bash
# 1. Build and test the portable Rust engine
cargo test --workspace
cargo run -p fd-daemon

# 2. Build and test the native macOS Swift host (works with CommandLineTools or Xcode)
swift build --package-path macos
swift run --package-path macos FreeDiveMacCoreTests
swift run --package-path macos FreeDiveMacHost --smoke-check
```
