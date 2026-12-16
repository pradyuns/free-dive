# Free Dive on Mac · User experience

**Proposed behavior for review.** Give one command, watch the work and intervene when needed. The goal is to ask for approval only at a step that spends money, sends something outside the draft, deletes an item or makes another consequential change the user cannot reliably undo.

The [current Mac pilot](../macos/LOCAL_PILOT.md) supports a narrower set of reviewed drafts, document creation and verified navigation. The payment, external send and private handoff examples below describe future product behavior. See the [engineering handoff](MAC_HANDOFF.md) for current evidence and gaps.

[Decisions for review](#decisions-for-review) · [Payment walkthrough](#payment-walkthrough) · [System diagram](system.svg) · [Technical approval flow](../ARCHITECTURE.md#approval-flow)

## A session from start to finish

```mermaid
flowchart TD
    Setup["One-time Mac setup<br/>Provider, voice and permissions"] --> Idle["Ready · Capture off"]
    Idle --> Quick["Hold shortcut"]
    Idle --> Live["Home → Start session"]
    Quick --> Scope["Check active window and permissions"]
    Live --> Scope
    Listen --> End["Release shortcut in quick mode<br/>or Stop in either mode"]
    End --> Idle
    Scope --> Listen["Listening · Say a command"]
    Listen --> Work["Acting · Show progress on screen"]
    Work --> Step{"What will this step do?"}
    Step -->|Reversible| Run["Perform it and check the result"]
    Step -->|Final commitment| Ask["Pause and show exact details"]
    Step -->|Private or uncertain| Handoff["Pause for manual control"]
    Ask -->|Physical approval| Check{"Details unchanged?"}
    Ask -->|Cancel or timeout| Stop["Stop and keep prepared work"]
    Check -->|Yes| Run
    Check -->|No| Stop
    Run -->|More work| Work
    Run -->|Done| Done["Show verified result"]
    Handoff -->|Fresh start| Scope
    Done -->|Still live| Listen
```

1. **Set up once.** Choose a provider and optional voice input in the Mac app. Explain what leaves the device before requesting permissions. Open Home after setup and on subsequent launches. Keep Provider, Voice & shortcuts and Permissions in the sidebar. Offer ChatGPT sign-in separately from OpenAI API, Anthropic and OpenRouter keys. Recheck permissions silently on later starts. Never restore an active session or approval.
   - **Quick use.** Hold the shortcut to activate Free Dive from another app. Release to end quick capture. The demo uses Control–Option–Space.
   - **Continuous use.** On Home, click **Start session** once. Bloom indicates activity across commands. Click **Stop session** to end. Releasing the shortcut does not end this mode. Keep the active app, microphone state and Stop control visible.
   - **Automatic scope.** Use the current eligible app without a picker. Revalidate permissions, document identity and privacy before sharing a changed window. Discard stale actions. Pause on unknown or protected context. Starting never authorizes a commitment.
2. **Give one instruction.** The status orb shows listening, then acting. A brief caption reflects the goal, such as “Drafting a reply to Sam.” The assistant responds visually. It never speaks back.
3. **Watch or steer.** The cursor and click-through annotations show progress without stealing focus. Scrolling, changing fields, editing text and opening review pages need no confirmation. If the user says “actually, make it shorter,” stop the old plan and use the current draft.
4. **Review only a commitment.** A native panel names the exact effect. Pause all automated input. Allow a deliberate click on the approval button after 300 ms on screen. A fresh physical Tab press targeted to the active panel must be unmodified and follow at least 300 ms of Tab inactivity while the panel is visible. Each Tab press, repeat or release restarts that interval. Consume that input locally. Regular Tab moves between fields. A held key, repeat, generated keystroke, spoken “yes,” model output or elapsed time can never approve.
5. **Verify and finish.** Recheck the target and details, dispatch the approved action once and look for evidence of success. Show “Sent to Sam” only after verification. If the app times out, show “Couldn’t verify. Check before retrying.” Never automatically repeat a send, deletion or charge.
6. **Stay in control.** Yield, pause and cancel all invalidate pending approval and preserve unsent work. End Session stops mic and screen capture and clears pending requests. Restarting cannot reuse an approval.

| Interruption | What Free Dive should do |
| --- | --- |
| Yield | Give the user control on deliberate mouse or keyboard input. Release any active drag. Keep listening. Each new input extends the yield. Only resume reversible work after input goes quiet and a subsequent observation confirms the same window, target, revision and intent. Otherwise wait for direction. |
| Pause | On “wait,” keep the task and wait for explicit resumption. Recheck the screen before continuing. |
| Cancel | On Escape or “stop,” discard pending actions. Never restart the cancelled task automatically. |

Treat pointing during “click here” as guidance when no drag is in progress. See the [synthetic Mac input probe](../macos/INPUT.md) for the tested cases and limitations.

## What the user sees

| State | Example on-screen text | What happens next |
|---|---|---|
| Listening | “Listening · Mail” | The active app and microphone state stay visible. |
| Acting | “Drafting a reply to Sam” | Keep working without stealing focus. Let the user interrupt. |
| Waiting for approval | “Send to Sam Chen · 1 attachment” with preview, **Tab to approve** and **Esc to cancel** | No automatic input while the panel is active. Show enough information to distinguish two people with the same name. |
| Private step | “Paused for sign-in · Resume when ready” | The user works privately. Never show the secret in the overlay. |
| Stopped | “Draft kept · Nothing sent” | Return control and keep the current work. |
| Outcome unknown | “Couldn’t verify the order · Check order history” | Never claim failure or success without evidence. Do not retry automatically. |
| Done | “Sent to Sam Chen” | Display a brief result. Stay silent. |

**Scope matters.** The assistant should stop once the requested goal is complete. A draft-only request must never become a send request. If two recipients match, clarify which one before drafting. That is a missing detail, separate from permission to send. Live interpretation of the goal, recipient and outcome is still planned.

## Where the pause belongs

| Request | Proceed without prompting | Pause once at the final effect |
|---|---|---|
| “Draft a reply to Sam” | Find the thread, write and format the draft | None. Stop at the draft, even if Send is visible |
| “Send Sam the notes” | Find Sam, compose, attach and preview | Show account, recipient, message preview and attachments immediately before sending |
| “Message the project channel” | Open the channel and compose | Show workspace, channel and text before Enter if Enter sends |
| “Order the blue backpack” | Choose the item, add to cart, review shipping and total | Show merchant, item, quantity, currency, all-in total and payment method suffix before the charge |
| “Delete these files” | Identify and select the files, open a safe review dialog | Show count, location and Trash versus permanent deletion before the operation takes effect |

The **effect** determines the pause. Enter may insert a newline, submit a search or send a chat. A one-click purchase commits immediately. A Delete button that only opens a known review dialog is preparation. Ask at the dialog’s final button. Never use a click to discover whether it was final.

## Payment walkthrough

Example with fictional data. The user asked to buy one bag. With a request to compare prices or prepare a cart, stop before purchase and show the result without soliciting payment.

```mermaid
sequenceDiagram
    actor U as User
    participant F as Free Dive
    participant S as Store
    U->>F: Buy one blue backpack
    F->>S: Select item and open order review
    opt Login, card details or authentication needed
        F-->>U: Privacy pause, take over
        U->>S: Complete the private step manually
        U->>F: Resume on a safe review screen
    end
    S-->>F: Order details and total
    F-->>U: Trail Goods · 1 bag · USD 54.20 · Visa 4242
    alt Cancel or let the prompt expire
        F-->>U: Stopped, cart preserved
    else Approve this order
        U->>F: Physical Tab or click Approve
        F->>S: Recheck order and total
        alt Same order and same target
            F->>S: Place order once
            S-->>F: Receipt or uncertain result
            F-->>U: Show status without automatic retry
        else Price, account or selection changed
            F-->>U: Approval expired, no charge attempted
        end
    end
```

**Privacy pause is different from approval.** Suspend capture and uploads for the private step, discard queued context and let the user handle passwords, card numbers, CVV and authentication codes directly. Resume only after an explicit user action and a fresh safe observation. If authentication itself could complete the purchase, hand over before that point. If the user already paid, do not press Pay again. If the host cannot establish the effect, stop and explain what is uncertain.

## Decisions for review

Please answer these before wiring the native panel. The proposed defaults below are open for discussion. The final-step-only rule is already decided.

| Decision | Proposed default | Why it matters |
|---|---|---|
| **Payments.** Should the first release click Pay after approval, or leave that click to the user? | Allow one approved click only for a verifiable one-time total with a saved method. Hand off subscriptions, transfers, unknown totals and authentication to the user. | A second charge or recurring obligation may be hard to reverse. |
| **Approval gesture.** Should Tab work while the panel is visible or only when it has focus? | Require a visible, focused native prompt and a fresh unmodified Tab press or click. Escape cancels. Expiration cancels. | Ordinary keyboard navigation must never authorize a purchase or send. |
| **Multiple items.** What can one approval cover? | One operation on an exact, visible selection. Allow a single bulk delete with count and preview. Separate sends and charges each need their own approval. | A changed selection, recipient, draft, attachment or amount invalidates the approval. |
| **Missing evidence.** What should users see when an app hides the target or outcome? | Explain the uncertainty and offer manual control. Keep the draft or cart. Never guess or retry a commitment. | Users need to tell “nothing happened” apart from “it may have gone through.” |

## What to test together

- Count prompts per completed task. Draft only, navigate and edit should produce zero. A successful send, saved-method purchase or deletion should produce exactly one per commitment.
- Change the recipient, attachment, total or selected files while the prompt is open. The old approval must fail. Simulate a lost receipt and verify there is no second submission.
- Try spoken approval, held Tab, synthetic Tab and ordinary Tab in the editor. None may approve. Try Escape and manual takeover while waiting.
- Check outgoing data during login and payment handoff with synthetic secrets. Verify no private frame, crop or accessibility text leaves the app.
- Report time waiting for the human separately from model and desktop latency. Count unnecessary prompts, manual handoffs and missed commitments alongside task success.
