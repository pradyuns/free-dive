# free-dive Architecture

`free-dive` is an open-source, model-agnostic voice and live-vision desktop assistant targeting **macOS first**, structured around a portable Rust core so future Windows support does not require rewriting protocol, safety, memory, or provider logic.

Its core differentiators are:
1. **Model & serving choice** — switch freely between hosted realtime APIs and high-throughput vision endpoints (including self-hosted `vLLM` / `SGLang`), with zero heavy local VLM weights on the laptop.
2. **On-device pre-upload redaction** — redact password vaults, banking windows, notification banners, and secure fields locally in capture-buffer pixels before encoding or network transmission.
3. **Auditable, fail-closed execution** — classify every input step (clicks, shortcuts, typed control characters, drags, and AX actions) synchronously and require physical native approval for external or destructive sinks.
4. **Task-level throughput** — while raw token inference speed is a property of the remote model and serving stack, client architecture directly controls *how many model round-trips a desktop task requires* (via direct `AXMenuBar` invocation, semantic target snapping, and high-cadence Adapter B endpoints).

---

## 1. Unified Single-Process Runtime Architecture (Dev == Release)

Rather than maintaining two divergent transports (Unix domain sockets in development vs. static FFI in release), `free-dive` uses **one runtime boundary in both development and shipping builds**: a signed native macOS Swift `.app` linking the portable Rust core (`libfd_core.a`) over a versioned C-ABI, signed with a stable local Apple Development certificate so macOS TCC permissions (Screen Recording, Accessibility, Microphone) persist across incremental rebuilds.

*(In the repository today, `crates/fd-daemon` serves solely as a headless mock test runner against `fd-driver-mock` so CI and Rust crates run without macOS TCC grants.)*

```mermaid
flowchart LR
    subgraph APP["FreeDive.app — Signed Native macOS Host (Swift)"]
        SCK["ScreenCaptureKit + Opaque Pixel Redactor"]
        MIC["CoreAudio Mic Capture + Spectral Feature Extractor"]
        AX["AXUIElement Hit-Test, Focus Lookup & Menu Crawler"]
        HID["Serial Cancellable HID Queue + Tagged CGEventTap Monitor"]
        P1["Panel 1: Permanent Click-Through WKWebView (Strict CSP Ink Only)"]
        P2["Panel 2: Native AppKit Top-Center Status Orb"]
        P3["Panel 3: Native AppKit Physical Confirmation Panel"]
    end

    subgraph RUST["libfd_core.a — Portable Rust Core"]
        PROTO["fd-protocol (Geometry, InkCommand vs. HostUiCommand, OsDriver)"]
        SAFE["fd-safety (Fail-Closed Step Classifier, Domain/Bundle Rules, Input Ledger)"]
        EXEC["fd-executor (Step-by-Step Authorizer)"]
        MEM["fd-memory (Bounded Hot Ring, Warm Ledger, Redacted Keyframe Vault)"]
        AUD["fd-audio (VAD Persistence Gate & Contiguous Deictic Dwell Resolver)"]
        MOD["fd-models (Adapter A: Omni-WS | Adapter B: Vision + Streaming STT)"]
    end

    APP <-->|"In-Process Versioned C-ABI (Dev & Release)"| RUST
```

### Current Scaffold vs. Planned Implementation

| Implemented & unit-tested in repo today | Planned for Milestones 0–3 |
|---|---|
| Top-left <-> `AppKit` primary-display coordinate flip (Rust & Swift) and half-open `[0, 1000]` display bounds validation | Live `ScreenCaptureKit` stream, Retina downscale/foveal crop, and capture-buffer pixel painting |
| Exhaustive fail-closed `classify_step` across `Click`, `Shortcut` (`Cmd+Enter`), `TypeText` (`\n`, secure fields), `Drag`, `Scroll`, `Move`, `Wait` | Live `AXUIElement` traversal with independent walk deadlines and `libproc` child-TTY inspection in `macos/` |
| Separation of untrusted `InkCommand` (`DrawVector` primitives, zero `innerHTML`, strict CSP) from trusted `HostUiCommand` | Live `WKWebView` bundle scheme hosting and native AppKit confirmation button/hotkey wiring |
| `SyntheticInputLedger` with `eventSourceUserData` tag fast-path and `250 ms` inactivity distance reset | Empirical macOS tap verification (`.cghidEventTap` post -> `.cgSessionEventTap` listen-only callback) |
| Validated tool schemas & decoders (`fd-models`), byte-bounded session memory (`fd-memory`), contiguous deictic dwell check (`fd-audio`) | Live WebSocket adapters (OpenAI Realtime, Gemini Live, Vision+STT) and CoreAudio 512-pt FFT feature extraction |

---

## 2. Atomic `SCContentFilter` Exclusion + Opaque Occlusion Masks (Zero-Frame-Leak Defense)

Apple now documents `NSWindow.SharingType.none` as an unused legacy constant, and forum reports confirm it does not reliably hide windows from `ScreenCaptureKit` on macOS 15.4+. Neither `SCContentFilter` alone nor bounding-rect masks alone are sufficient by themselves:
- **Bounding-rect masks alone have a 1-frame TOCTOU race:** if `1Password` opens or moves between `CGWindowListCopyWindowInfo` and the next captured frame, it could appear unmasked for one frame.
- **`SCContentFilter` exclusion alone creates a see-through hazard on vaults:** omitting a frontmost `1Password` window causes `ScreenCaptureKit` to composite and expose whatever background window sits *behind* `1Password`, and tempts the model to click coordinates physically covered by the vault.

`free-dive` combines **both** in defense-in-depth:
1. **Atomic Compositor Omission (`SCContentFilter`):** Exclude both `free-dive`'s own overlay app AND known vault/OS-auth applications (`1Password`, `Bitwarden`, `Keychain`, `SecurityAgent`, `PassKitUI`, `NotificationCenterUI`) in `SCContentFilter(display:excludingApplications:exceptingWindows:)` (`exceptingWindows: []`). Because `WindowServer` applies app exclusions atomically per frame, a newly opened vault window **never leaks for even a single frame**.
2. **Opaque Occlusion Masks in Capture-Buffer Pixels:** Paint solid blackout rectangles over known protected windows (cross-platform bundle IDs *and* Windows executable names like `1password.exe` / `credentialuibroker.exe`), strict dot-delimited sensitive browser hosts (`paypal.com`, `*.bank` — rejecting `notpaypal.com` false matches), `.env` editors, and `AXSecureTextField` bounds so background windows underneath an excluded vault are not revealed and the model sees the region is off-limits.

---

## 3. Fail-Closed Authorization, Multi-Monitor Ink & Anti-Self-Approval

1. **All-Step Fail-Closed Classification (`fd-safety::classify_step`, `fd-executor`):**
   - `BurstExecutor` derives `expected_window_id` from the trusted host (`frontmost_window_id()`), never from model arguments.
   - Every step (`Click`, `Move`, `Scroll`, `Drag` both endpoints, `TypeText`, `Shortcut`, `Wait`) is classified synchronously; `Err(...)` on `hit_test()` or `focused_target()` fails closed (`RiskTier::Red`, zero steps injected).
2. **Anti-Self-Approval Native Confirmation (Voice & Synthetic Events Never Approve):**
   - Untrusted models can emit `InkCommand`s only; `HostUiCommand::PresentNativeConfirmation` renders in a separate native AppKit panel offset from the target click point.
   - While confirmation is pending, **the host pauses all synthetic HID injection** and the confirmation panel **rejects any `NSEvent`/`CGEvent` carrying our synthetic `eventSourceUserData` tag**. Voice may cancel/pause, never approve.
3. **Per-Display Strict-CSP Ink Panels (`ui/overlay/`):**
   - `OverlayPanelManager` maintains **one permanent `ignoresMouseEvents = true` ink `NSPanel` per active display**, translating global top-left coordinates to display-local CSS offsets (`point - displayOrigin`) so negative-origin secondary monitors render cleanly.
   - `InkCommand::DrawVector` uses bounded primitives built via `createElementNS` + `textContent` (zero `innerHTML`) under `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; base-uri 'none'; form-action 'none'`.
4. **Host-Owned Cancellable HID Queue, Tagged Synthetic `Esc` & 4-Frame Adaptive VAD:**
   - Every synthetic mouse AND keyboard event (including synthetic `Esc` presses) carries `CGEventField.eventSourceUserData = magicTag`, so synthetic `Esc` never trips the physical `Esc` kill switch and multi-waypoint drags abort cleanly between waypoints.
   - `VadPersistenceGate` requires **4 consecutive `20 ms` frames (`80 ms`)** above an adaptive ambient-noise-floor margin (`ambient + 12 dB`), preventing an unaligned `40 ms` mechanical key click straddling three frame boundaries from false-aborting actions.

---

## 4. Provider Constraint Matrix (Grounded in Official Docs)

Local capture cadence, uploaded frame cadence, model-visible frame freshness, and verified UI actions/minute are distinct metrics governed by each backend's actual protocol limits:

| Property | OpenAI `gpt-realtime` (Adapter A) | Google `gemini-3.8-live` (Adapter A) | Vision + Streaming STT (Adapter B: Claude, Grok, `vLLM`/`SGLang`/Fireworks `Qwen3-VL`, `UI-TARS`) |
|---|---|---|---|
| **Visual input** | Discrete `input_image` conversation items (`data:image/jpeg;base64,...`) | Individual video frames capped at **1 FPS** | Event-triggered overview + `1:1` foveal crops; **not capped at 1 FPS** (5–10+ obs/s achievable on dedicated `vLLM`/`SGLang`/Fireworks endpoints) |
| **Audio input** | PCM16 @ `24 kHz` | PCM16 @ `16 kHz` native | Streaming STT (`<150 ms` partial/endpointed transcripts) |
| **Silent visual UX** | `output_modalities: ["text"]` + function tools | Model requires `AUDIO` response modality; client consumes tool calls and drops audio bytes before playback | Native text + structured tool calls (zero audio output) |
| **Session window** | Up to 60-minute Realtime session; explicit rollover reconstruction | **2-minute** uncompressed audio+video limit (~10-min socket lifetime); requires `SlidingWindow` context compression + `sessionResumption` | Stateless/application-managed sliding window (`fd-memory`) |
| **Best fit** | Low-latency conversational steering + discrete visual snapshots | Low-cadence voice-guided tasks (`<= 1` visual state check/sec) | High-cadence closed-loop visual tasks, fine Retina grounding, and self-hosted privacy |

---

## 5. Winning Interactive Latency on Adapter B: Speech-Onset Context Prefill & BYOK Controls

While raw single-token serving latency on proprietary checkpoints belongs to the provider, **post-speech time-to-first-action (TTFA)** is heavily determined by *when* context prefill happens:

1. **Speech-Onset Context & KV-Cache Prefill (Hiding Prefill Under User Speech):**
   - Naive Vision+STT pipelines wait until the user finishes a 1.5s utterance + 300ms endpointing silence *before* capturing a screenshot and prefilling ~2,700 image/AX tokens (`~800–1,200 ms` post-speech lag).
   - Instead, on **VAD speech onset (`T = 0 ms`)**, `free-dive` immediately snapshots the redacted dirty frame + active `AXMenuBar`/focus landmarks and **prefills/warms the provider's KV prompt cache while the user is still speaking**, paired with lightweight `<150 MB` local Metal streaming ASR (macOS native `SpeechAnalyzer` / CoreML Whisper-turbo — distinct from multi-GB local VLMs — or Deepgram WS).
   - At speech end, ~95% of input tokens are already warm in KV cache; appending the short final transcript onto a high-throughput low-reasoning endpoint (`500–1,000+ tok/s` on Baseten / Fireworks / SGLang, or prompt-cached Claude Haiku/Sonnet 5.5) collapses post-speech TTFA dramatically (to be benchmarked directly in Milestone 0).
2. **Direct `AXMenuBar` Invocation & Semantic Target Snapping:**
   - Invoking `AXPress` on cached menu items (without opening nested visual menus, and without retrying `kAXErrorCannotComplete` blindly) plus snapping near-miss model clicks to interactive `AXUIElement` centers turns 4-click menu hunts into 1 round-trip.
3. **BYOK Cost & Privacy Guardrails:**
   - **Dirty-Frame-Only Uplink & Live Cost Meter:** Frames upload only on perceptual screen change or speech onset, and the status UI tracks live token/minute spend from provider usage events so always-on BYOK sessions never produce surprise bills.
   - **Startup Capability Check & Data-Retention Warnings:** Startup validates vision + tool-calling support against a tested model shortlist and warns if an uncompensated tier (e.g., Gemini free tier) logs frames/audio for model training.
