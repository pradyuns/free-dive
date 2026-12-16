# Free Dive Mac handoff for Fable

Updated December 15, 2026 Pacific time. The last tested local release is [`80b2b53`](https://github.com/pradyuns/free-dive/commit/80b2b53cb26f4aeed1b8a1de52f24067473c348e). The handoff and acceptance report follow in a documentation commit.

**Start with the installed app.** The pilot completed a 26-request session in one process, moved through four real Safari actions and created, verified and closed a real TextEdit document. The next release decision depends on microphone and shortcut behavior when launched from Finder, permission retention and the speech errors in the [acceptance report](MAC_ACCEPTANCE.md). The wider [product walkthrough](USER_FLOW.md) still includes work beyond this pilot.

## First session on the project

1. Check `git status -sb`, `git fetch origin main` and `git log -1 --oneline origin/main`. Start from the integrated code on `origin/main`. Preserve any existing work on setup or experiment branches. Older checkouts may only contain the setup demo.
2. Read [AGENTS.md](../AGENTS.md), the [pilot guide](../macos/LOCAL_PILOT.md), the [acceptance report](MAC_ACCEPTANCE.md) and the latest handoff on CHA-31. Use the issue keys below to find the corresponding tickets in Linear. Check ownership before changing a shared interface.
3. Build with `macos/build-pilot --release` after fetching Cargo dependencies. Follow [offline checks](../macos/LOCAL_PILOT.md#offline-checks) before any [real app checks](../macos/LOCAL_PILOT.md#real-app-checks). Test a staged copy before replacing an installed app. Run the bundle check at the revision used to build it.
4. Keep the test environment clear of unrelated windows. Use tagged, synthetic content. Never repeat a creation with an uncertain receipt. The previous one-note test permission was consumed. Do not create, remove or inspect real user notes as a regression test.

## Who owns the next work

### Fable and Prad

1. **Establish the launch and permission baseline** on CHA-11, CHA-13 and CHA-29. A release build seals both executables. The default ad hoc signature can lose privacy grants on a rebuild. With an approved local signing identity, install two builds at the same path and compare **This Mac** after each Finder launch. Check denial, recovery and restart without prompting on startup. Keep certificates and keys off the repository.
2. **Close the physical voice loop** on CHA-20. First try Speak → “Create a note saying buy milk” → Finish → inspect → Discard. Then test the opt-in Control–Option–Space shortcut from an isolated scrollable window. Record release to transcript and first and later verified effects separately. Test early release, interruption, changing the active app, a quiet speaker and a delayed device. Stop should clear pending work. A new request should work without a restart. Preserve preview for spoken tab changes and automatic endings.
3. **Keep the app usable through failures.** Investigate the isolated session-guard exit described in the report. Distinguish process exit, lost focus and changed windows in the test without relaxing ownership. Follow up on recipient entry interrupted by looking up an address. If draft recovery is added, make it explicit and retire all old approvals. Keep the live composer work coordinated with CHA-35.
4. **Connect the core in stages.** Integrate CHA-34 into the app only after both implementations agree on ordinary, cancelled, ambiguous and late requests. Preserve failure without replay. Keep the setup demo and overlay separate until their state can use the same turn, cancellation and permission boundaries as the pilot. Implement fuller session and physical approval behavior under CHA-18 and CHA-19 before attempting consequential actions.
5. **Prove a benefit before expanding access.** Compare optional remote planning against the local path on identical tasks, measuring errors, first verified action, later actions, human wait and cost. Report model, transport and sample counts. Use only authorized requests and synthetic data. Keep private steps local and opt-in. No evidence here supports continuous cloud audio or display upload.

### Chandhan

The following four issues are assigned in Linear. They can proceed independently of hardware permission testing.

| Issue | Deliverable | Integration boundary |
| --- | --- | --- |
| CHA-34 | Versioned, in-process Rust intent API and parity tests under CHA-12 | Keep the existing helper for comparison. Prove reset, cancellation, malformed input and zero replay before switching callers. |
| CHA-35 | Native unsent Mail and Messages verification | Use synthetic recipients and a dedicated profile. Return in the recipient field must only resolve it. Check exact displayed fields and zero sends. |
| CHA-36 | Spoken selection between two synthetic contacts with the same name | Bind each option to a live directory revision. Expired or ambiguous choices confer no authority. Keep the literal fallback for real contacts. |
| CHA-37 | Reduce wrong voice previews on held-out clips | Test the same recordings on both paths. Separate wrong previews from wrong effects and missed valid goals. Preserve literal content and the spoken tab review. |

Post interface changes, blockers and handoffs to CHA-31. Keep detailed evidence on the affected issue. None of these four tickets grants permission to contact anyone, send a message or use a personal account for a test.

## Where the behavior lives

The release script [build-pilot](../macos/build-pilot) packages the [SpokenActions target](../macos/Sources/SpokenActions) and the [Rust intent helper](../crates/fd-safety/examples/spoken_intent.rs). The local app does not yet link the full Rust session and model stack.

| Path within SpokenActions | Responsibility and checks to preserve |
| --- | --- |
| `Run.swift`, `PilotWindow.swift`, `PilotView.swift`, `PilotAccess.swift` | Bundle entry points, menus, status and permission recovery. Start with the ordinary app path. Fixture-only creation hooks are excluded from release. |
| `Pilot.swift`, `LocalRequest.swift`, `DraftRevision.swift` | One turn owns async results. Stop, replacement, expiry and lost focus invalidate pending work. Classify the operation separately from literal draft text. |
| `IntentBridge.swift` | Background startup, bounded exchanges, an explicit ready handshake and a replacement helper after failure. Never retry the failed request. |
| `QuickShortcut.swift`, `ShortcutWindow.swift`, `Microphone.swift`, `MicrophoneEndpoint.swift` | Pin the invoking window before activation. End on release or a bounded quiet interval. Drain queued audio to the cutoff and reject known gaps. An acoustic pause cannot prove that the user has finished. |
| `NewDocument.swift`, `ComposeDraft.swift`, `ComposeHandoff.swift` | One creation attempt and exact readback. Notes permits one extra final LF. A composer request cannot verify presentation or delivery. Editing requires a fresh review. |
| `DesktopPlan.swift`, `MacSurface.swift` | Refresh a pinned window for each new command. Recheck reviewed plans and every step against the expected state. Verify scroll position or tab selection before proceeding. Keep general clicks and live drags disabled. |
| `PilotVisual.swift`, `VisualWatch.swift`, `VisualGuidance.swift` | Time-limited, selected TextEdit window only. Scope checks bracket capture. Report local changes or coarse phrase location. Refuse stale frames. |
| `PilotPlanner.swift`, `PilotPlannerStream.swift` | Explicit text-only OpenRouter request. Validate the entire plan, then require local review. No provider fallback on local rejection. |

## What stays separate

- The real app leaves Send to the user. Sample approvals and sends are simulated. Payment, deletion, arbitrary input posting and real contact resolution remain outside this release.
- The app uses installed dictation and a local command grammar. The experimental Apple language model scored 10/24 constrained classifications in a small synthetic study and misclassified vetoes. It has no authority in the app.
- The 1.6-second speech endpoint is acoustic. CHA-33 still needs semantic endpoint evidence. The selected-window watch does not complete the private-step requirements of CHA-16. Scoped navigation covers only part of CHA-17.
- Run `python3 -B macos/Tests/pilot_report.py` for local events and add `--tests` for automated sessions. Record issue markers, versions, counts and timings. Keep raw user content, account addresses, audio, screen pixels and credentials out of reports.
