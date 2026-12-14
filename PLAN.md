# free-dive Execution Plan (macOS Milestone 1 -> Cross-Platform Expansion)

## 1. Strategic Summary

- **Goal:** Replicate all 8 OpenAI Skydive launch capabilities on **macOS first** while beating Skydive on **model freedom** (Gemini Live, OpenAI Realtime, Claude, Grok, `vLLM`/Fireworks Qwen3-VL & UI-TARS), **client-side pre-capture privacy**, **speculative burst speed**, and **zero-rewrite Windows portability**.
- **No Local VLM Weights:** Zero 4B–8B local model RAM/thermal drain; all intelligence runs over low-latency remote WebSockets/HTTP streams paired with `<2 ms` local Rust/Swift hardware reflex loops.
- **No Language Switch Later:** 85% of `free-dive` is written once in portable Rust (`crates/*`), paired with a thin 15% native macOS SwiftPM host (`macos/`) and shared HTML/SVG overlay (`ui/overlay/`). Windows slots in later via `crates/fd-driver-windows` (`windows-rs`) with zero changes to the core engine.

---

## 2. Two-Person Parallel Ownership Split (Zero Merge Conflicts)

With `crates/fd-protocol` and `crates/fd-driver-mock` frozen on `main`, two developers (and their parallel coding agents) can build concurrently across disjoint directories from Day 1:

| Track | Owner | Directories Owned | Core Deliverables |
|---|---|---|---|
| **Track A — Native macOS Runtime, HID Reflexes & 3-Panel Desktop Ink HUD** | **Dev A** | `macos/*`, `crates/fd-executor`, `ui/overlay/*` (+ `crates/fd-driver-macos` UDS client) | `ScreenCaptureKit` (`2 FPS` idle -> `10–15 FPS` adaptive ROI burst) + Metal Layer-0 pre-capture blackout + Peripheral/Fovea encoder; 3-panel `NSPanel` (`sharingType = .none`) hosting `WKWebView` SVG/checklist/scoreboard HUD + top-center Orb (`Default`/`Fastest` speed toggle) + Hover-Confirm Pill; `CGEvent` dispatcher + `16 pt` AX snap cone + `0.2 ms` per-step burst diff + `<2 ms` physical/Esc kill switch; `SafeAXHitTest` + `<25 ms` `AXMenuBar`/tooltip/bundle introspector. |
| **Track B — Model Streaming, Unseen-App Preloader, Voice/VAD, Memory & Safety Brain** | **Dev B** | `crates/fd-models`, `crates/fd-atlas`, `crates/fd-audio`, `crates/fd-memory`, `crates/fd-safety`, `crates/fd-daemon` | **Adapter A** (`omni_ws`: Gemini Live + OpenAI Realtime) & **Adapter B** (`vision_stt`: Claude / Grok / `vLLM` / Fireworks Qwen3-VL & UI-TARS + `<150 ms` STT); **`fd-atlas` Unseen-Software Preloader** (instant app-focus capability index + out-of-band background docs sidecar + `~/.freedive/app-skills/` cache); 512-pt FFT VAD (`60 ms` gate) + `ActiveIntentState` scope-ceiling/chatter gate + `<15 ms` reflex undo; 4-Tier Memory; Layer 0/1/2 safety enclave. |

> **Contract Rule:** Any change to `crates/fd-protocol` lands as a tiny standalone PR agreed on by both tracks so `MockOsDriver` and `FreeDiveMacHost` never drift.

---

## 3. Phased Milestones & Concrete Work Breakdown

### Milestone 1 — Live End-to-End Voice + Desktop Ink + Safe Click Loop (Days 1–4)
- **[A1] `ScreenCaptureKit` Dual-Vision + Adaptive ROI Stream (`macos/`):** Dirty-frame stream emitting `1024px` peripheral overview + `1:1` Retina `512x512` foveal crop + `local_wall_clock_iso` header, auto-boosting from `2 FPS` idle to `10–15 FPS` ROI during active scrubbing/webcam motion, with Layer 0 pre-capture blackout masks.
- **[A2] 3-Panel Capture-Excluded Overlay (`macos/` + `ui/overlay/`):**
  - Permanent click-through fullscreen `WKWebView` canvas (`draw_text` with in-place color/font-size restyling, `draw_svg`, `pin_checklist`, `update_checklist_item`, `update_scoreboard`, `clear_overlay`).
  - Non-activating Top-Center Orb `NSPanel` (`Default` vs. `Fastest` speed mode toggle) + anchored Hover-Confirm Pill `NSPanel`.
- **[A3] High-Speed HID + `<2 ms` Kill Switch (`macos/` + `fd-executor`):** `CGEvent` click, smooth interpolated drag (`>= 12` waypoints @ `6–12 ms`), speculative cursor pre-move during partial speech, `SyntheticInputLedger` echo filter, and physical mouse (`> 18 pt`) / `Esc` instant burst abort.
- **[B1] Adapter A — Gemini Live & OpenAI Realtime Omni-WS (`fd-models`):** Multiplexed mic PCM16 (`16 kHz`/`24 kHz`) + adaptive screen frames + tool-call stream (`draw_*`, `execute_action_burst`, `recall_frame`) with silent visual output (`response_modalities: ["TEXT"]` / tool-only, zero TTS voiceover) and `thinking_budget: 0` in `Fastest` mode.
- **[B2] CoreAudio Mic + Zero-Weight FFT VAD + Deictic Timeline (`fd-audio`):** Always-on mic capture, 512-pt FFT speech vs. keyboard-click gate (`60 ms` persistence), VAD barge-in atomic tripwire, and `"click right here"` monotonic dwell resolver.
- **[B3] Layer 0 & Layer 1 Safety Gate (`fd-safety`):** `1Password`/Bitwarden/Keychain/`.bank`/`.env` pre-capture masking + `<1 ms` hit-test classification routing `Send`/`Delete`/TTY terminal clicks into the Hover-Confirm Pill.

### Milestone 2 — Universal Model Freedom, Intelligent CPS & Unseen-Software Preloader (Days 5–8)
- **[B4] Adapter B — Universal Vision + `<150 ms` Streaming STT (`fd-models`):** Support Anthropic Claude, xAI Grok, and OpenAI-compatible `vLLM` / `SGLang` / Fireworks / Together endpoints (Qwen3-VL, UI-TARS, GUI-Owl) driven by event-triggered keyframes + compact AX landmarks.
- **[A4] `SafeAXHitTest`, `16 pt` Snap Cone & `<25 ms` App Introspector (`macos/`):** `40 ms` timeout AX hit-tester, `16 pt` semantic target snapping, direct `<2 ms` `AXPress` on cached `AXMenuBar` items (even without hotkeys), zero-click `AXHelp` icon tooltip probing, local `<App>.app/Contents/Resources/` keymap/`.sdef` scanning, and Electron `AXManualAccessibility` wake (excluding VS Code/Slack).
- **[B8] `fd-atlas` Unseen-Software Docs Sidecar & Local Skill Cache (`fd-atlas`):** Triggered on app focus (`T + 50 ms` out-of-band HTTP doc/shortcut fetcher, zero main-loop blocking) + persistent `~/.freedive/app-skills/<bundle_id>.json` crystallized recipes (`0.1 ms` reload) & shareable community TOML packs.
- **[A5] Guarded Speculative Bursts & `0.2 ms` Per-Step Diff (`fd-executor`):** Execute 3–8 step macros at `5–15 ms/step`, checking `64x64` luma hash + focused AX hash between steps so failed dropdowns/modals halt in `10 ms` instead of blind spraying.
- **[B5] `ActiveIntentState`, Chatter Filter & `<15 ms` Reflex Undo (`fd-audio` + `fd-models`):** Pinned `{ active_goal, scope_ceiling, reversible_undo_stack }` rejecting room chatter (`NoOpChatterIgnored`), gating uncommanded commits above scope ceiling, and firing `<15 ms` reflex undo (`Cmd+Z` / state restore) on `"No, go back"`.

### Milestone 3 — 4-Tier Long-Horizon Memory & Parallel Intent Watchdog (Days 9–12)
- **[B6] 4-Tier Memory Engine (`fd-memory`):** Perceptual-diff Tier 1 Hot ring (`<3k` visual tokens), Tier 2 deterministic Warm ledger (`0 ms` LLM cost), Tier 3 RAM Keyframe Vault (`recall_frame(id)`), and Tier 4 background Cold compactor with seamless WebSocket session rotation past 10–15 minute provider limits.
- **[B7] Layer 2 Parallel Intent Watchdog (`fd-safety`):** Out-of-band fast verifier checking every few seconds that executed tool calls match the user's actual spoken intent (defending against indirect prompt injection rendered on web pages or emails).
- **[A6] Single-Bundle `.app` Packaging & Onboarding (`macos/`):** Bundle `fd-daemon` inside `FreeDive.app/Contents/MacOS/`, add 1-screen Screen Recording / Accessibility / Microphone permission onboarding, and provider API-key / custom `vLLM` endpoint picker.

### Milestone 4 — Windows Native Host Plug-In (Post-Mac Launch)
- **[W1] `crates/fd-driver-windows` (`windows-rs`):** Implement `OsDriver` via `Windows.Graphics.Capture` (DXGI), `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)` + `WS_EX_TRANSPARENT | WS_EX_LAYERED` 3-window `WebView2` overlay, `SendInput` + `WH_MOUSE_LL` (`LLMHF_INJECTED`), and `IUIAutomation`. Zero changes required in `fd-protocol`, `fd-models`, `fd-memory`, `fd-safety`, `fd-audio`, `fd-executor`, or `ui/overlay`.

---

## 4. Skydive 8-Demo Parity & Superiority Acceptance Matrix

| # | Skydive Stream Benchmark | Required Primitives | Target Metric |
|---|---|---|---|
| 1 | **Silent Desktop Ink (`02:11`)** | `draw_text`, `draw_svg`, `clear_overlay` on Panel 1 (`sharingType = .none`) | `0` self-capture feedback loops; `0` stolen clicks |
| 2 | **Chrome 2048 Autonomous (`02:34`)** | Instant voice keystrokes + 8-step speculative key bursts | `>= 300` actions/min; `<2 ms` physical/voice abort |
| 3 | **Gmail Formatting + Send Gate (`03:25`)** | Rich selection/font shortcuts + Layer 1 `Yellow` Hover-Confirm Pill over `Send` | 100% intercept before `Send` fires; verbal `"Yes"` releases |
| 4 | **Excalidraw + Room Chatter (`04:45`)** | Always-on mic + chatter vs. command filter + smooth interpolated vector drags | Zero false drags during side conversation |
| 5 | **Video Timeline Scrubbing (`06:21`)** | Continuous drag + live peripheral/fovea frame stream + overshoot self-correction | Sub-second visual seek & pause on target subject |
| 6 | **Photo Booth RPS Scoreboard (`07:08`)** | Live webcam watching + `update_scoreboard` anchored badges + shutter click | Real-time score overlay updates without blocking UI |
| 7 | **Illustrator + Reference Sketchpad (`08:10`)** | `draw_svg` reference clock + `pin_checklist` + `update_checklist_item` + vector edits | Live `[x]` scratchpad tracking across multi-minute task |
| 8 | **Hands-Free Premiere Pro (`12:50`)** | Active-app menu shortcut index + foveal slider drags + `"No, go back"` `1 ms` Undo | Flat TTFT after `>10 min` editing via 4-Tier Memory |
