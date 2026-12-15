# free-dive Execution Plan

## 1. Guiding Principles

1. **Feasibility Before Breadth:** Measure real speech-to-action latency, effective frame freshness, and grounding accuracy across our candidate remote backends in **Milestone 0** before committing to broad feature work.
2. **One Runtime Boundary (Dev == Release):** Build and test against a single signed macOS Swift `.app` linking `libfd_core.a` over C-ABI, alongside `fd-driver-mock` for deterministic headless Rust tests.
3. **Fail-Closed Safety First:** Every input action (`Click`, `Shortcut`, `TypeText`, `Drag`, `Scroll`, `Move`) passes synchronous authorization; failed target lookups block execution; native approval is physical-only; model ink never touches `innerHTML` or host approval chrome.

---

### Delivery sequence

See the [user experience and decisions for review](docs/USER_FLOW.md). Measure zero prompts for preparation and exactly one for each final commitment. Stop on protected or unresolved actions without offering an approval bypass.

The two tracks share a [system design](ARCHITECTURE.md#1-planned-single-process-runtime). Milestone 0 determines which provider and capture path to carry into the first integrated build. Use the [command timing diagram](ARCHITECTURE.md#command-timing) to place the latency measurements.

```mermaid
flowchart TD
    M0["M0 · Test grounding, latency and privacy"] --> Gate{"Usable provider and<br/>safety checks pass?"}
    Gate -->|No| Retry["Narrow scope or change provider"]
    Retry --> M0
    Gate -->|Yes| Contract["Agree on protocol and C ABI"]
    Contract --> A["Track A · Swift host<br/>Capture, controls and panels"]
    Contract --> B["Track B · Rust core<br/>Models, audio and policy"]
    A --> M1["M1 · One verified action<br/>with physical approval when needed"]
    B --> M1
    M1 --> M2["M2 · Verify each step<br/>across multiple providers"]
    M2 --> M3["M3 · Long sessions and Mac packaging"]
    M3 -.-> W["M4 · Future Windows host"]
```

---

## 2. Milestone 0 — Feasibility & Latency Spike (1–2 Days, Go/No-Go Gate)

Use a controlled test window, synthetic data and an opt-in microphone. **Voice commands go in. Only visual feedback and authorized actions come out.** No TTS or audio playback. Measure any provider-generated audio cost even when the client discards it.

1. Test Gemini Live and OpenAI Realtime with direct microphone input. Prefer text and tools, discard any audio and check session resumption, frame limits and compression.
2. Test a vision model with an input transcript. Compare local recognition with streaming STT on short commands, names and corrections. Record memory, installation size and endpointing delay. No specific Whisper model is required.
3. Compare hosted Claude and a low-latency endpoint such as Baseten, Fireworks or self-hosted SGLang. Check vision, tool support and cache eligibility before testing. Use identical tasks and record the actual model and settings.

### Three Spike Benchmarks
1. **Randomized Target Grounding:** Click randomized labeled controls (standard buttons vs. dense 14pt toolbar icons, with and without foveal crop / AX snap).
2. **State-Dependent Loop (2048):** Execute one keyboard move per *newly observed* board state (measuring real verified moves/min under each provider's actual frame cadence rather than blind key bursts).
3. **Final-step approval.** Draft and edit without prompts. Verify one approval at Send, whether invoked by click or keyboard. Repeat for a message, test payment and deletion. Use the [acceptance checks](docs/USER_FLOW.md#what-to-test-together).

### Required Measurements (Report Median & Exploratory p95 + Trial Count `N`)
- **First action.** Compare waiting for speech to end, preparing the frame locally during speech, and provider prefill where supported. Timestamp speech end, first token, first complete validated tool call, first dispatched input and observed UI change. Track task success and first-try accuracy alongside latency.
- **Later steps.** For each new state, record frame age, time to validated action, dispatch and verified effect. Count retries and verified actions per minute separately from token throughput.
- **Prefill and cost.** Report attempted, eligible and confirmed cache hits as counts and hits per attempt. Mark unavailable usage data unknown. Include prefix minimums, writes, reads, stale frames, false speech triggers, discarded requests and audio charges in $/hour.
- **Audio interference.** Test side conversations and video playback through speakers. Count false stops and wasted prefills. Compare echo cancellation and verify a fresh stop command still interrupts.
- **Live macOS checks**
  1. Verify only allowed content reaches the outbound queue. Open and move a synthetic vault mid-stream, switch to a protected tab or `.env` in the same window and change focus to a secure field. Inspect outgoing overviews, crops and AX metadata. Check for exposed background content and confirm stale policy generations are dropped.
  2. Verify `CGEventField.eventSourceUserData` tag survival from `.cghidEventTap` post to a non-root `.cgSessionEventTap` listen-only callback across moves, clicks, drags, scrolls, and key events.
  3. Measure physical mouse takeover and `Esc` cancellation latency from hardware event receipt to final emitted drag waypoint and button-up cleanup.

### Milestone 0 Exit Gate
- At least one provider path achieves responsive interactive control on all 3 spike tasks; **0** prohibited injections in the fail-closed safety suite; **0** unredacted protected-window fixtures in outgoing frame dumps. Observed latencies establish the quantitative targets for Milestones 1–3 (narrowing scope or adapting the provider strategy if any backend falls short).

---

## 3. Parallel Two-Person Ownership Split (Post-Milestone 0)

Once the C-ABI header (`crates/fd-core`) and Milestone 0 findings lock in, two developers can execute in parallel with minimal file overlap while testing continuously against `fd-driver-mock` and the shared signed `.app`:

| Track | Owner | Directories Owned | Focus |
|---|---|---|---|
| **Track A — Native macOS Host, Cancellable HID Queue & 3-Panel UI** | **Dev A** | `macos/*`, `ui/overlay/*`, C-ABI host bindings | Signed `FreeDive.app` bundle (stable dev cert), `ScreenCaptureKit` stream (`SCContentFilter` allowlist + capture-buffer opaque blackout masks + Retina overview/fovea encoder), CoreAudio mic capture, `.cgSessionEventTap` tagged takeover monitor + serial cancellable HID/waypoint queue, bounded-deadline `AXUIElement` hit-test/focus/menu crawler, strict-CSP `WKWebView` ink panel + native AppKit Orb & physical Confirmation panel. |
| **Track B — Model Adapters, Safety Policy, Audio Processing & Memory** | **Dev B** | `crates/fd-models`, `crates/fd-safety`, `crates/fd-executor`, `crates/fd-memory`, `crates/fd-audio` | OpenAI Realtime (`gpt-realtime`), Gemini Live (`gemini-3.8-live` with `SlidingWindow` compression + `sessionResumption` + silent audio drop), and Adapter B (`Vision + Streaming STT` for Claude / Grok / `vLLM` / Fireworks); strict tool decoders; fail-closed step authorization & secret scrubbing; 512-pt FFT VAD feature extractor & contiguous deictic dwell binder; byte-bounded session memory. |

> **Protocol Rule:** Changes to `crates/fd-protocol` or the C-ABI header land as small, jointly reviewed PRs first.

---

## 4. Dependency-Ordered Product Milestones

### Milestone 1 — Safe Single-Step Loop, Minimal AX Gate & Native Physical Approval
- **[A0]** One-time local developer signing setup script (`scripts/setup-dev-cert.sh`) establishing a stable `CFBundleIdentifier` + local code-signing cert so neither developer hits ad-hoc macOS TCC resets on daily Swift/Rust rebuilds.
- **[A1]** Signed single-process `FreeDive.app` linking `libfd_core.a`, explicit `SCContentFilter` inclusion of approved windows with policy generation checks **plus** capture-buffer opaque occlusion masks for protected apps, strict sensitive browser hosts (via minimal browser AX URL extractor), `NotificationCenterUI` banners, and `AXSecureTextField` rects, with **dirty-frame-only uplink**.
- **[A2]** Multi-display 3-role UI: one permanent click-through `WKWebView` ink panel per active `NSScreen` (display-local coordinate translation under `default-src 'none'` CSP) plus native AppKit Orb (with live session cost meter) and anti-self-approval physical confirmation panel (pause input, show exact details, accept a fresh physical Tab or approval click, reject synthetic events, cancel on Escape or timeout).
- **[A3]** Resolve the active document, attached windows and effect of each step. Bind the effect to a revision that changes with the transaction or selection. Implement `AXUIElement` hit-test & `focused_target` resolver (with self-PID guard and independent deadline) + `libproc` child-TTY terminal check + host-owned cancellable HID queue (tagging all synthetic mouse & `Esc`/key events via `eventSourceUserData`).
- **[B1]** Production implementation of the top Milestone 0 adapter(s) — including session compression and resumption where supported, **Speech-Onset KV-Prefill** for Adapter B, startup model capability validation, free-tier data-logging warning, and fail-closed `BurstExecutor` integration.
- **[B2]** Feed timestamped PCM from the Swift host to Rust for 512-point FFT and four-frame voice detection. Define when interruption flags reset between utterances. Sample the pointer periodically during listening so a parked cursor still yields dwell evidence. Use separate input transcription only for Adapter B.

### Milestone 2 — Multi-Provider Support (Adapter B), AX Grounding & Verified Multi-Step Plans
- **[B3]** Adapter B (`Vision + Streaming STT`) supporting Anthropic Claude, xAI Grok, and OpenAI-compatible `vLLM` / `SGLang` / Fireworks / Together endpoints (`Qwen3-VL`, `UI-TARS`) with capability-aware frame scheduling.
- **[B4]** Second Realtime WebSocket adapter (including Gemini Live sliding-window compression & session resumption).
- **[A4]** `AXUIElement` hit-testing with independent walk deadline + self-PID guard, selective Electron `AXManualAccessibility` wake (excluding VS Code/Slack), semantic target snapping, and local on-focus `AXMenuBar` / `AXHelp` capability indexing (no automatic external network lookups). Add a typed `AXPress` step with live path and title validation through `classify_step` before any direct menu invocation.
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
