# free-dive Architecture: Zero-Rewrite Foundation to Replicate & Beat Skydive

## 1. The Foundational Language Decision (Why We Never Rewrite Later)

A critical risk when starting **macOS-first** with **Windows next** is picking one of two broken foundations:

1. **Trap A — Pure Swift Monolith:** Fast on macOS Day 1, **fatal for Windows**. When Windows support begins, 100% of the WebSocket Omni-Stream multiplexers, 4-tier memory engine, safety classifiers, VAD/deictic timeline, and speculative burst state machine have to be rewritten in another language.
2. **Trap B — Pure Rust (`objc2`) / Single-Window Tauri Monolith:** Avoids Swift, **fragile on macOS**.
   - Apple's lowest-latency capture and accessibility APIs (`ScreenCaptureKit` `SCStream` + Metal `IOSurface`, `NSPanel`, `AXUIElement`, CoreAudio voice processing) are Swift/ObjC-first; fighting raw `objc2` bindings introduces subtle thread/block crashes.
   - Worse, **a single fullscreen transparent WebView window cannot do race-free selective click-through**: toggling `ignoresMouseEvents` over IPC whenever the cursor nears the top-center orb or Gmail `Send` hover-confirm pill causes dropped clicks and focus theft.
   - Finally, **macOS TCC invalidates Screen Recording and Accessibility permissions whenever a monolithic binary's signature changes on recompile**, crippling developer iteration speed.

### Our Foundation: 85% Portable Rust Brain + 15% Thin Native OS Host + Shared Web Ink HUD

```mermaid
flowchart LR
    subgraph OS["15% Thin Native OS Host (macOS SwiftPM today | windows-rs later)"]
        SCK["ScreenCaptureKit + GPU Pre-Mask"]
        AX["SafeAXHitTest + Chromium Wake + Menu Crawler"]
        HID["CGEvent Injector + 60ms/4pt Synthetic Ledger + <2ms Kill Switch"]
        P1["Panel 1: Permanent Click-Through Fullscreen WKWebView Ink Canvas"]
        P2["Panel 2: Non-Activating Top-Center Orb NSPanel"]
        P3["Panel 3: Non-Activating Anchored Hover-Confirm Pill NSPanel"]
    end

    subgraph CORE["85% Portable Rust Engine (Never Rewritten for Windows/Linux)"]
        PROTO["fd-protocol (Canonical Top-Left + [0,1000] Contracts)"]
        SAFE["fd-safety (Layer 0 Shield + Layer 1 Hit Gate + Layer 2 Watchdog)"]
        EXEC["fd-executor (3-8 Step Speculative Bursts + <2ms Tripwires)"]
        MEM["fd-memory (4-Tier Hot / Warm Ledger / Keyframe Vault / Cold Compactor)"]
        AUD["fd-audio (512-pt FFT VAD 60ms Gate + Deictic Dwell Binder)"]
        MOD["fd-models (Adapter A: Omni-WS | Adapter B: Universal Vision + <150ms STT)"]
    end

    OS <-->|"Local UDS Control + Shared-Memory Frame Ring (or Static FFI in Release .app)"| CORE
```

**Why this beats both traps and beats OpenAI Skydive:**
- **Zero language switch when adding Windows:** `crates/fd-*` (85% of the codebase) and `ui/overlay/*` stay **100% untouched**. Windows simply plugs in `crates/fd-driver-windows` (`windows-rs`: `Windows.Graphics.Capture` DXGI, `WDA_EXCLUDEFROMCAPTURE`, `SendInput` + `WH_MOUSE_LL` `LLMHF_INJECTED`, `IUIAutomation`, `WebView2`).
- **Zero TCC permission resets during daily development:** `FreeDiveMacHost` stays stably signed with Screen Recording + Accessibility + Microphone permissions while `fd-daemon` (Rust) can recompile 200x/day without re-prompting macOS TCC. For end-user distribution, `fd-daemon` bundles directly inside `FreeDive.app/Contents/MacOS/`.
- **Zero click-steal race conditions (3-Panel `NSPanel` Overlay):**
  1. **Canvas `NSPanel`** (`sharingType = .none`, `ignoresMouseEvents = true` **permanently**): Renders arbitrary model-authored `<svg>`, text callouts, checklists, and scoreboards at 120Hz ProMotion while **never** intercepting clicks or deactivating Chrome, Illustrator, or Premiere Pro.
  2. **Orb `NSPanel`** (`sharingType = .none`, `.nonactivatingPanel`): Interactive top-center pill below the menu bar.
  3. **Hover-Confirm `NSPanel`** (`sharingType = .none`, `.nonactivatingPanel`): Materializes directly over `(x, y)` (e.g., Gmail `Send`) on Layer 1 `Yellow` actions without stealing keyboard focus from the target app.

---

## 2. Five Hard Battle-Tested macOS Invariants Baked Into Commit #1

1. **Multi-Monitor & Retina Coordinate Law (`fd-protocol::geometry`, `MacCoordinateTransform`):**
   - Canonical wire coordinates are **Top-Left logical points** (`CGEvent` / `AXUIElement` native) plus `[0, 1000]` normalized coordinates for model prompts.
   - Flipping into `AppKit` (`NSPanel` / `NSScreen`) uses **ONLY the primary display's logical height (`H_primary = CGDisplayBounds(CGMainDisplayID()).height`)** — `appkit_y = H_primary - ax_y` for points and `H_primary - rect.y - rect.height` for rects. Using a secondary monitor's height breaks negative-origin external displays.
2. **Physical vs. Synthetic Mouse Echo Ledger (`fd-safety::SyntheticInputLedger`):**
   - `CGEvent.post(tap: .cghidEventTap)` echoes back into global `CGEventTap` monitors on macOS. Every synthetic post is recorded in a `1.0s` ring buffer; monitor events within **`<= 60 ms`** and **`<= 4.0 pt`** are suppressed as echoes, while non-synthetic human movement `> 18.0 pt` trips the `<2 ms` physical kill switch.
3. **Self-PID AX Deadlock Guard & Selective Chromium Wake (`SafeAXPolicy`):**
   - System-wide `AXUIElementCopyElementAtPosition` deadlocks if called off-main-thread over our own process's non-click-through panel. Always resolve `ownerPID` via `CGWindowListCopyWindowInfo` (excluding `ownWindowNumbers`), refuse `ownerPID == ownPID`, and query `AXUIElementCreateApplication(ownerPID)` with `40 ms` `AXUIElementSetMessagingTimeout` (`120 ms` total walk budget).
   - Wake Electron/Chromium apps once per `(pid, launchDate)` via `AXManualAccessibility = true`, **strictly excluding** `com.microsoft.vscode`, `com.microsoft.vscodeinsiders`, and `com.tinyspeck.slackmacgap`.
4. **Dynamic TTY Terminal & Risk Classification (`fd-safety`):**
   - Walk child PIDs up to depth 3 (`proc_listchildpids` + `proc_pidinfo(PROC_PIDTBSDINFO)`) rather than relying on hardcoded terminal app lists; any descendant with a controlling TTY (`e_tdev`) or shell binary marks the window as a live terminal host (`Yellow` confirm gate on execution).
5. **Zero-Weight VAD Persistence & Deictic Cursor Binding (`fd-audio`):**
   - `-65 dBFS` floor + 512-pt Hann FFT formant/rumble ratio + **3-frame (`60 ms`) persistence** prevents 20–40 ms mechanical keyboard/mouse clicks from false-aborting action bursts.
   - Deictic speech (`"click right here"`) binds to intentional cursor dwell clusters (`[-250 ms, +50 ms]`, `<= 12 pt` span, `>= 60 ms` dwell) on a shared monotonic clock — never inventing mid-motion interpolated coordinates.

---

## 3. Core Subsystems Designed to Outperform OpenAI Skydive

| Subsystem | OpenAI Skydive Limitation | `free-dive` Advantage |
|---|---|---|
| **Model & Cost Lock** | Locked to $200/mo ChatGPT Pro, weekly caps, Mac-only, US-only | **Adapter A** (Gemini Live, OpenAI Realtime BYOK) + **Adapter B** (Claude, Grok, Fireworks/Together/`vLLM`/`SGLang` Qwen3-VL / UI-TARS + `<150 ms` STT) |
| **Action Throughput** | Cloud RTT per single click slows repetitive UI work | **Guarded Speculative Bursts (3–8 steps @ `5–15 ms/step`)** + active-app menu **Shortcut-First Execution (`1 ms`)** + `<2 ms` hardware tripwires |
| **Visual Precision** | Single downscaled stream struggles on dense Retina timelines | **Peripheral (`1024px`) + Fovea (`1:1` native Retina crop)** + top AX element landmarks |
| **Long-Horizon Sessions** | Context bloat increases TTFT after multi-minute video/design work | **4-Tier Memory:** Hot ring (`<3k` tokens), Warm deterministic diff ledger (`0 ms`), RAM Keyframe Vault (`recall_frame`), Cold async WS compactor |
| **Safety & Privacy** | Relies on proprietary internal model activation probe | **Client-Side 3-Layer Safety Enclave:** Layer 0 GPU Pre-Capture Pixel Shield (`1Password`/`.env`/`.bank` blacked out *before* encoding), Layer 1 `<1 ms` AX Hit-Test Gate, Layer 2 Parallel Intent Watchdog |
