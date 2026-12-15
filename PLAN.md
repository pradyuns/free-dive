# free-dive Execution Plan

## 1. Guiding Principles

1. **Feasibility Before Breadth:** Measure real speech-to-action latency, effective frame freshness, and grounding accuracy across our candidate remote backends in **Milestone 0** before committing to broad feature work.
2. **One Runtime Boundary (Dev == Release):** Build and test against a single signed macOS Swift `.app` linking `libfd_core.a` over C-ABI, alongside `fd-driver-mock` for deterministic headless Rust tests.
3. **Fail-Closed Safety First:** Every input action (`Click`, `Shortcut`, `TypeText`, `Drag`, `Scroll`, `Move`) passes synchronous authorization; failed target lookups block execution; native approval is physical-only; model ink never touches `innerHTML` or host approval chrome.

---

## 2. Milestone 0 — Feasibility & Latency Spike (1–2 Days, Go/No-Go Gate)

Before splitting into parallel multi-milestone feature tracks, build a minimal end-to-end spike streaming a single controlled test window + opt-in mic across our initial **Tested Model Shortlist**:
1. **Gemini `gemini-3.8-live`** (Adapter A: cheapest native audio+1 FPS screen stream, discarding audio output, with `SlidingWindow` compression + `sessionResumption`),
2. **OpenAI `gpt-realtime-2.1`** (Adapter A: discrete dirty `input_image` + `output_modalities: ["text"]`), and
3. **Fast Adapter B (`Speech-Onset KV-Prefill` + Local Metal ASR / Streaming STT)** comparing **Claude Sonnet/Haiku 5.5** (computer-use + prompt caching) and a **`500–1,000+ tok/s` Baseten / Fireworks / self-hosted `SGLang` endpoint** (`UI-TARS-1.5` / `Qwen3-VL` / fast low-reasoning flash model on AX-rich tasks), prefilling screen + AX context at VAD speech onset while the user is still talking.

### Three Spike Benchmarks
1. **Randomized Target Grounding:** Click randomized labeled controls (standard buttons vs. dense 14pt toolbar icons, with and without foveal crop / AX snap).
2. **State-Dependent Loop (2048):** Execute one keyboard move per *newly observed* board state (measuring real verified moves/min under each provider's actual frame cadence rather than blind key bursts).
3. **Gated Form Compose:** Fill a mock email compose form and verify 100% interception on both `Send` click and `Cmd+Enter` shortcut until physical native confirmation.

### Required Measurements (Report Median & Exploratory p95 + Trial Count `N`)
- **Speech-end -> first validated tool call -> first dispatched HID event -> observed UI state change** (comparing naive post-speech upload vs. **speech-onset context/KV prefill**), plus **running $/hour cost** computed directly from each API's usage metadata.
- **Visual change -> corresponding model tool call** on reactive tasks, plus frame age at execution.
- **Live macOS OS-primitive checks:**
  1. Verify `SCContentFilter(display:excludingApplications:exceptingWindows:)` (`exceptingWindows: []`) omits our three `NSPanel`s cleanly on current macOS.
  2. Verify `CGEventField.eventSourceUserData` tag survival from `.cghidEventTap` post to a non-root `.cgSessionEventTap` listen-only callback across moves, clicks, drags, scrolls, and key events.
  3. Measure physical mouse takeover and `Esc` cancellation latency from hardware event receipt to final emitted drag waypoint and button-up cleanup.

### Milestone 0 Exit Gate
- At least one provider path achieves responsive interactive control on all 3 spike tasks; **0** prohibited injections in the fail-closed safety suite; **0** unredacted protected-window fixtures in outgoing frame dumps. Observed latencies establish the quantitative targets for Milestones 1–3 (narrowing scope or adapting the provider strategy if any backend falls short).

---

## 3. Parallel Two-Person Ownership Split (Post-Milestone 0)

Once the C-ABI header (`crates/fd-core`) and Milestone 0 findings lock in, two developers can execute in parallel with minimal file overlap while testing continuously against `fd-driver-mock` and the shared signed `.app`:

| Track | Owner | Directories Owned | Focus |
|---|---|---|---|
| **Track A — Native macOS Host, Cancellable HID Queue & 3-Panel UI** | **Dev A** | `macos/*`, `ui/overlay/*`, C-ABI host bindings | Signed `FreeDive.app` bundle (stable dev cert), `ScreenCaptureKit` stream (`SCContentFilter` self-exclusion + capture-buffer opaque blackout masks + Retina overview/fovea encoder), CoreAudio mic capture, `.cgSessionEventTap` tagged takeover monitor + serial cancellable HID/waypoint queue, bounded-deadline `AXUIElement` hit-test/focus/menu crawler, strict-CSP `WKWebView` ink panel + native AppKit Orb & physical Confirmation panel. |
| **Track B — Model Adapters, Safety Policy, Audio Processing & Memory** | **Dev B** | `crates/fd-models`, `crates/fd-safety`, `crates/fd-executor`, `crates/fd-memory`, `crates/fd-audio` | OpenAI Realtime (`gpt-realtime`), Gemini Live (`gemini-3.8-live` with `SlidingWindow` compression + `sessionResumption` + silent audio drop), and Adapter B (`Vision + Streaming STT` for Claude / Grok / `vLLM` / Fireworks); strict tool decoders; fail-closed step authorization & secret scrubbing; 512-pt FFT VAD feature extractor & contiguous deictic dwell binder; byte-bounded session memory. |

> **Protocol Rule:** Changes to `crates/fd-protocol` or the C-ABI header land as small, jointly reviewed PRs first.

---

## 4. Dependency-Ordered Product Milestones

### Milestone 1 — Safe Single-Step Loop, Minimal AX Gate & Native Physical Approval
- **[A0]** One-time local developer signing setup script (`scripts/setup-dev-cert.sh`) establishing a stable `CFBundleIdentifier` + local code-signing cert so neither developer hits ad-hoc macOS TCC resets on daily Swift/Rust rebuilds.
- **[A1]** Signed single-process `FreeDive.app` linking `libfd_core.a`, atomic `SCContentFilter` exclusion (both own app and vault/OS-auth apps with `exceptingWindows: []`) **plus** capture-buffer opaque occlusion masks for protected apps, strict sensitive browser hosts (via minimal browser AX URL extractor), `NotificationCenterUI` banners, and `AXSecureTextField` rects, with **dirty-frame-only uplink**.
- **[A2]** Multi-display 3-role UI: one permanent click-through `WKWebView` ink panel per active `NSScreen` (display-local coordinate translation under `default-src 'none'` CSP) plus native AppKit Orb (with live session cost meter) and anti-self-approval physical Confirmation panel (pauses host HID queue, offsets from click point, rejects `eventSourceUserData`-tagged synthetic events).
- **[A3]** Minimal `AXUIElement` hit-test & `focused_target` resolver (with self-PID guard and independent deadline) + `libproc` child-TTY terminal check + host-owned cancellable HID queue (tagging all synthetic mouse & `Esc`/key events via `eventSourceUserData`).
- **[B1]** Production implementation of the top Milestone 0 adapter(s) — including **Gemini Live 2-minute `SlidingWindow` compression & `sessionResumption`**, **Speech-Onset KV-Prefill** for Adapter B, startup model capability validation, free-tier data-logging warning, and fail-closed `BurstExecutor` integration.
- **[B2]** CoreAudio/local-Metal ASR & 512-pt Hann FFT 4-frame (`80 ms`) adaptive-floor VAD + contiguous deictic cursor dwell binding.

### Milestone 2 — Multi-Provider Support (Adapter B), AX Grounding & Verified Multi-Step Plans
- **[B3]** Adapter B (`Vision + Streaming STT`) supporting Anthropic Claude, xAI Grok, and OpenAI-compatible `vLLM` / `SGLang` / Fireworks / Together endpoints (`Qwen3-VL`, `UI-TARS`) with capability-aware frame scheduling.
- **[B4]** Second Realtime WebSocket adapter (including Gemini Live 2-minute sliding-window compression & session resumption).
- **[A4]** `AXUIElement` hit-testing with independent walk deadline + self-PID guard, selective Electron `AXManualAccessibility` wake (excluding VS Code/Slack), semantic target snapping, and local on-focus `AXMenuBar` / `AXHelp` capability indexing (no automatic external network lookups).
- **[A5/B5]** Step-verified multi-action plans (re-verifying window ID, focus, and state transitions between steps; voice interruption cancels cleanly without issuing blind `Cmd+Z`).

### Milestone 3 — Long-Horizon Sessions, Hardening & Packaging
- **[B6]** Byte-bounded 4-tier session memory (redacted hot frames, deterministic warm action ledger, session-scoped keyframe vault `recall_frame`, and async context compaction across WebSocket rollovers).
- **[B7]** Defense-in-depth out-of-band intent monitor flagging drift from the user's spoken goal (complementing, never replacing, synchronous Layer 1 step gates).
- **[A6]** Notarized macOS `.app` packaging, permission health UX (detecting revoked TCC or disabled event taps mid-session), and provider/endpoint configuration UI.

### Milestone 4 — Windows Native Host (`windows-rs`)
- **[W1]** Validate Windows capture/exclusion (`Windows.Graphics.Capture` DXGI, `WDA_EXCLUDEFROMCAPTURE`, `SendInput` + `WH_MOUSE_LL` `LLMHF_INJECTED`, `IUIAutomation`, `WebView2`) and adapt `OsDriver` contracts where Windows semantics differ from macOS.

---

## 5. Scenario Backlog & Observable Acceptance Criteria

*(Inspired by real-time voice+vision desktop workflows; concrete latency targets will be locked after Milestone 0 measurements.)*

| Scenario | Exercised Capabilities | Observable Correctness & Safety Criteria |
|---|---|---|
| **1. Desktop Ink & Restyling** | `draw_text` (color/size updates by `id`), `draw_vector`, `clear_ink` | Zero self-capture feedback loops; zero `innerHTML` sinks; zero outbound WebView requests under CSP; zero stolen clicks |
| **2. State-Dependent 2048** | Keyboard actions gated on newly observed board state | Zero blind moves ahead of observed tile spawns; immediate stop on physical mouse move, `Esc`, or spoken `"stop"` |
| **3. Email Compose & Send Gate** | Rich text editing + `Send` click and `Cmd+Enter` interception | Both clicking `Send` and pressing `Cmd+Enter` halt with 0 dispatched events until physical native approval; spoken `"yes"` never approves |
| **4. Live Canvas + Room Chatter** | Smooth cancellable host drag queue + chatter vs. command filtering | Side conversation produces `NoOpChatterIgnored`; mid-drag physical mouse takeover aborts remaining waypoints and releases mouse-down cleanly |
| **5. Video Timeline Seek** | Drag/scrub + capability-aware frame cadence (Adapter B vs. 1 FPS Live) | Reaches and pauses on target visual cue; frame age at action logged |
| **6. Live Webcam Scoreboard** | `update_scoreboard` + reactive visual trigger | Score overlay updates accurately without occluding or stealing focus from target app |
| **7. Vector App + Pinned Checklist** | `draw_vector` reference sketch + `pin_checklist` + `update_checklist_item` | Checklist state stays synchronized with completed canvas steps across multi-minute session |
| **8. NLE Timeline & Direct Menu Actions** | Local `AXMenuBar` invocation + foveal slider drags + explicit state-verified undo | Direct menu commands fire without multi-click menu hunting; memory footprint and turn latency stay bounded across >10 min session |
