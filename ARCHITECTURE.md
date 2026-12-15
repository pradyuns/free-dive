# free-dive Architecture

`free-dive` is an open-source, model-agnostic voice and live-vision desktop assistant targeting **macOS first**, structured around a portable Rust core so future Windows support does not require rewriting protocol, safety, memory, or provider logic.

**Voice is input only.** A realtime adapter can send opt-in mic audio directly to a model. The vision adapter needs a transcript, so it can use local or hosted speech recognition. Whisper is one optional transcription candidate. No recognizer is bundled or selected. The assistant responds through on-screen ink and authorized actions. It never plays a voice response. Request text/tools where supported and discard any unavoidable audio output. Count that output in provider costs.

## 1. Planned single-process runtime

Development and release will use one signed Swift app linking the Rust core over a versioned C ABI. Today `fd-daemon` runs the mock driver only. The diagram shows the intended integration.

[![Planned system showing the Swift host, Rust core, chosen provider and separate paths for visual feedback and authorized input](docs/system.svg)](docs/system.svg)

The dashed line shows the next desktop observation. A completed input event alone does not establish that the application did what the user asked. AX refers to macOS Accessibility, which supplies evidence about focus, windows and controls.

### Mock demo

Run `cargo run -p fd-daemon` to trace this path today. The [smoke runner](crates/fd-daemon/src/main.rs) supplies the proposed click and a simulated Send button. It exits with the prompt pending. No model connection, screen permission or real email is involved.

```mermaid
sequenceDiagram
    participant D as fd-daemon
    participant E as fd-executor
    participant S as fd-safety
    participant M as Mock driver
    D->>M: Set the hit label to Send
    D->>E: Propose one click
    E->>M: Read the active window group
    M-->>E: Process and root window
    E->>S: Classify the click
    S->>M: Resolve the control under the pointer
    M-->>S: Send button in scope
    S->>M: Resolve the effect of this click
    M-->>S: Commit message, revision 1
    S-->>E: Yellow, confirmation required
    E->>M: Request a prompt with a host-only nonce
    E-->>D: ConfirmationRequired
    D->>M: Check the input log
    M-->>D: Zero injected steps
```

### Current Scaffold vs. Planned Implementation

| Available in the scaffold | Planned host and provider work |
|---|---|
| Rust and Swift coordinate transforms, Rust half-open display bounds | Live ScreenCaptureKit stream, Retina crops, policy checks and pixel masking |
| Rust effect checks and one-use approval with a mock driver, plus an in-memory Swift Tab filter | Resolve live AX targets, effects and window relationships. Verify physical input origin. Pause the native input queue during confirmation, offset the AppKit panel and reject synthetic events |
| Swift panel factory and JS display-origin translation | Create one click-through ink panel per display and call `freeDiveSetDisplayOrigin` when screens change |
| Synthetic event ledger, 250 ms takeover reset and mock step dispatch | Host-owned cancellable waypoint queue, tagged input, event tap verification and drag cleanup |
| Model schemas and ink decoders, four-frame speech gate, dwell resolver and bounded memory | Model transports, mic capture, FFT features, transcription and session resumption |

## 2. Planned capture and privacy checks

Start with an explicit list of allowed windows in `SCContentFilter`. Keep the overlay, vaults, authentication prompts and notification windows out of the capture. An exclusion list built at startup cannot cover a process that launches later. Paint opaque masks over protected regions too, since omitting a foreground window can reveal the content behind it.

Before capture, record the window inventory, protected bounds, active tab and field sensitivity with a `policy_generation`. Recheck before encoding and sending each overview or crop. Drop uncertain frames, queued uploads and speculative context if the generation, window set, geometry or sensitivity changes. Refresh the filter and masks before resuming. Apply the same policy to AX metadata. A tab switch or an editor opening a secret can leave the window ID unchanged.

### Capture decisions

The same checks apply to overview frames, detail crops and the accessibility metadata that accompanies them. The planned host repeats the final check for queued requests, including speculative prefill.

```mermaid
flowchart TD
    A["Record window, tab and field state"] --> B{"Can the host determine<br/>what is safe to share?"}
    B -->|Yes| C["Capture allowed windows only"]
    C --> D["Mask protected regions<br/>and filter AX metadata"]
    D --> E{"Policy still current<br/>before encoding?"}
    E -->|Yes| F["Encode the redacted frame"]
    F --> G{"Still current at upload?"}
    G -->|Yes| H["Send approved context"]
    B -->|No| X["Drop affected data and<br/>invalidate queued context"]
    E -->|No| X
    G -->|No| X
    X --> Y["Refresh policy before retrying"]
```

These checks reduce risk. They cannot prove that no transient state occurred between observations. Exclude content whose sensitivity cannot be established and test with synthetic fixtures in Milestone 0.

## 3. Action authorization and ink

- **Scope.** One serialized `BurstExecutor` serves a host session. Pin the process and root document for a burst. Refresh the host-provided set of attached menus, sheets and popovers before each step. A different document or process, failed lookup, missing element identity or secure field blocks that step. Check both drag endpoints. Crossing into an attached window alone does not require a prompt. The live host must recheck identity at dispatch.
- **Keyboard.** `TypeText` requires recognized text focus and rejects control characters and Unicode line/paragraph separators. `ShortcutKey` is a closed enum shared with the host. Classify the live command binding. Tab navigation, formatting and editing run silently. Enter requires approval when it sends a message.
- **Confirmation.** Only a final external or destructive commitment is yellow. Yellow stops the burst and blocks subsequent bursts. The executor stores the exact step, intent, window group and target evidence under a random single-use nonce visible only to the host. A matching host decision consumes it. Approval rechecks interrupts, scope, control identity and risk before dispatching just that step. Discard the remaining plan. The host must rotate element IDs when context changes and cancel on interruption, timeout or panel closure. Only a fresh physical Tab press in the active native panel or a click on its approval control may approve. Voice may cancel. Bind approval to the precise effect and its revision, including recipient, content, amount or selection.
- **Limits.** The host must establish the effect of the exact step independently of the model. A label alone cannot establish whether a control opens a dialog or commits a change. The mock uses example bindings. A real resolver for app-specific commands, icons, translated controls and generic OK buttons is still planned. Unknown effects and private fields stop automation without an approval prompt. Direct `AXPress` remains planned and requires a typed step, live menu-path resolution and the same classifier and confirmation flow.
- **Ink.** Only the trusted host can issue `HostUiCommand`. The model supplies bounded primitives with validated IDs. Global logical shape coordinates map through the SVG viewBox. Only the container moves into display-local coordinates. The renderer uses DOM constructors and text content under the page CSP.

### Approval flow

See the [user flow and payment example](docs/USER_FLOW.md). This is the [executor's](crates/fd-executor/src/lib.rs) decision for one proposed step. The tests simulate a trusted host response. Verifying physical input belongs to the planned native panel.

```mermaid
flowchart TD
    A["Resolve this step and its target"] --> B{"Effect?"}
    B -->|Private or unknown| Stop["Stop without dispatch"]
    B -->|Reversible| Run["Check target and dispatch once"]
    B -->|Final commitment| P["Pause new bursts<br/>Show exact details"]
    P --> Q{"Host decision"}
    Q -->|Cancel| Stop
    Q -->|Physical Tab or click| R{"Same target<br/>and details?"}
    R -->|No| Stop
    R -->|Yes| Run
```

An interruption or failed dispatch check stops the step. A wrong nonce leaves the original request pending. A matching decision consumes the nonce, even if revalidation fails. If the host cannot dismiss its prompt, the executor refuses further bursts until session restart. Only a normal green step can continue the original burst.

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

### Command timing

This planned Adapter B experiment overlaps work with speech. The example assumes local transcription and a green action. Separately record any approval wait for sensitive actions. Compare against an identical run that starts context preparation after speech ends.

```mermaid
sequenceDiagram
    participant H as Mac host
    participant C as Rust core
    participant P as Provider
    H->>C: Speech starts
    par Recognize the command
        H->>C: Stream mic samples and pointer times
        C->>C: Build partial transcript
    and Prepare visual context
        H->>C: Filtered frame and AX evidence
        opt User opted in and provider supports prefill
            C->>P: Warm eligible prefix
        end
    end
    H->>C: Speech ends, start first-action timer
    C->>C: Finalize transcript and check context
    alt Verified prefix is still reusable
        C->>P: Complete request using cached prefix
    else Stale or unavailable
        H->>C: Supply current approved context
        C->>P: Send full request
    end
    P-->>C: First token
    P-->>C: Complete proposed action
    C->>C: Validate tool and authorize step
    C->>H: Dispatch authorized input
    H-->>C: Observe effect, stop first-action timer
    Note over H,P: Time each later step from its own fresh observation
```
