# free-dive Architecture

`free-dive` is an open-source, model-agnostic voice and live-vision desktop assistant targeting **macOS first**, structured around a portable Rust core so future Windows support does not require rewriting protocol, safety, memory, or provider logic.

**Voice is input only.** A realtime adapter can send opt-in mic audio directly to a model. The vision adapter needs a transcript, so it can use local or hosted speech recognition. Whisper is one optional transcription candidate. No recognizer is bundled or selected. The assistant responds through on-screen ink and authorized actions. It never plays a voice response. Request text/tools where supported and discard any unavoidable audio output. Count that output in provider costs.

## 1. Planned single-process runtime

Development and release will use one signed Swift app linking the Rust core over a versioned C ABI. Today `fd-daemon` runs the mock driver only. The diagram shows the intended integration.

```mermaid
flowchart LR
    subgraph APP["FreeDive.app — Signed Native macOS Host (Swift)"]
        SCK["ScreenCaptureKit + Opaque Pixel Redactor"]
        MIC["Opt-in CoreAudio Mic Capture"]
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
        AUD["fd-audio (Spectral Features, VAD Persistence Gate & Contiguous Deictic Dwell Resolver)"]
        MOD["fd-models (Adapter A: Omni-WS | Adapter B: Vision + Streaming STT)"]
    end

    APP <-->|"In-Process Versioned C-ABI (Dev & Release)"| RUST
```

### Current Scaffold vs. Planned Implementation

| Available in the scaffold | Planned host and provider work |
|---|---|
| Rust and Swift coordinate transforms, Rust half-open display bounds | Live ScreenCaptureKit stream, Retina crops, policy checks and pixel masking |
| Rust classification and one-use approval tested with a mock driver | Resolve live AX targets and window relationships. Pause the native input queue during confirmation, offset the AppKit panel and reject synthetic events |
| Swift panel factory and JS display-origin translation | Create one click-through ink panel per display and call `freeDiveSetDisplayOrigin` when screens change |
| Synthetic event ledger, 250 ms takeover reset and mock step dispatch | Host-owned cancellable waypoint queue, tagged input, event tap verification and drag cleanup |
| Model schemas and ink decoders, four-frame speech gate, dwell resolver and bounded memory | Model transports, mic capture, FFT features, transcription and session resumption |

## 2. Planned capture and privacy checks

Start with an explicit list of allowed windows in `SCContentFilter`. Keep the overlay, vaults, authentication prompts and notification windows out of the capture. An exclusion list built at startup cannot cover a process that launches later. Paint opaque masks over protected regions too, since omitting a foreground window can reveal the content behind it.

Before capture, record the window inventory, protected bounds, active tab and field sensitivity with a `policy_generation`. Recheck before encoding and sending each overview or crop. Drop uncertain frames, queued uploads and speculative context if the generation, window set, geometry or sensitivity changes. Refresh the filter and masks before resuming. Apply the same policy to AX metadata. A tab switch or an editor opening a secret can leave the window ID unchanged.

These checks reduce risk. They cannot prove that no transient state occurred between observations. Exclude content whose sensitivity cannot be established and test with synthetic fixtures in Milestone 0.

## 3. Action authorization and ink

- **Scope.** One serialized `BurstExecutor` serves a host session. Pin the process and root document for a burst. Refresh the host-provided set of attached menus, sheets and popovers before each step. A different document or process, failed lookup, missing element identity or secure field blocks that step. Check both drag endpoints before requiring confirmation for a cross-window drag. The live host must recheck identity at dispatch.
- **Keyboard.** `TypeText` requires recognized text focus and rejects control characters and Unicode line/paragraph separators. `ShortcutKey` is a closed enum shared with the host. Only bare arrows can proceed without a shortcut prompt, subject to target policy.
- **Confirmation.** Yellow stops the burst and blocks subsequent bursts. The executor stores the exact step, intent, window group and target evidence under a random single-use nonce visible only to the host. A matching host decision consumes it. Approval rechecks interrupts, scope, control identity and risk before dispatching just that step. Discard the remaining plan. The host must rotate element IDs when context changes and cancel on interruption, timeout or panel closure. Only verified local physical input may approve. Voice may cancel.
- **Limits.** The classifier uses English keywords and separates intent from the target label. It can miss icon-only controls, translations and generic labels such as OK in a delete dialog. The fallback for ambiguous controls with sensitive intent is incomplete. Test contextual recognition before enabling real sensitive workflows. Direct `AXPress` remains planned and requires a typed step, live menu-path resolution and the same classifier and confirmation flow.
- **Ink.** Only the trusted host can issue `HostUiCommand`. The model supplies bounded primitives with validated IDs. Global logical shape coordinates map through the SVG viewBox. Only the container moves into display-local coordinates. The renderer uses DOM constructors and text content under the page CSP.

## 4. Provider experiments

| Candidate | Command input | Visual feedback and cost checks |
|---|---|---|
| Adapter A, OpenAI Realtime | Mic audio and discrete image updates | Request text and function calls. Measure image freshness and rollover cost |
| Adapter A, Gemini Live | Mic audio and sampled frames | Consume tools. Discard any response audio and track its cost. Measure effective frame rate and reconnection behavior |
| Adapter B, vision plus transcription | Local or streaming speech recognition, redacted frames and AX landmarks | Text and tools. Measure recognition delay, memory, frame age and cache reuse |

Verify endpoint capabilities at startup. Compare providers on the same tasks and inputs. Record local capture rate, upload rate, model-visible frame age and verified actions separately.

## 5. Speech-onset prefill experiment

At speech onset, prepare an approved frame and AX context while transcription runs. Compare local preparation alone, upload after speech ends and speculative prefix warming where supported. Only enable a paid warm-up with user opt-in. Reuse an unchanged prefix only if the model supports it and the minimum cacheable length is met. Discard speculative output and stale context. No action is authorized by prefill.

This can shorten the first action. Later actions still need fresh observations. Report time to first token, complete validated call, dispatch and observed effect separately. Record cache hits, false triggers and total cost including discarded requests. Throughput alone cannot predict task completion time. See [Milestone 0](PLAN.md) for the benchmark.
