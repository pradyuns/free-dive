# Free Dive Local acceptance report

December 15, 2026 Pacific time · [Source `80b2b53`](https://github.com/pradyuns/free-dive/commit/80b2b53cb26f4aeed1b8a1de52f24067473c348e) · CHA-20

**Ready for a supervised local pilot.** Real Safari and TextEdit tests passed. The complete live voice and physical approval session remains open. This report separates real app effects from speech replay and simulation.

## Tested build

- Apple M4 Pro, native arm64, macOS 26.4.1, Swift 6.3.3. The local release targets macOS 14. Voice uses the macOS 26 Speech framework and installed US English dictation.
- `app.freedive.localpilot` 0.1.0 (1). The release script signs the optimized helper and app ad hoc. Strict signature verification and checks of the bundle layout, revision, architecture, deployment targets and embedded helper passed. There was no external inference provider in these runs.
- Installed `FreeDiveLocal` SHA-256 is `7e0c7e544c91f5e852dc06c867741554e2a9ec1c36ed039646f5626697dfb7a2`.
- Installed `spoken_intent` SHA-256 is `50130e0f1b1b3f3a067e7295195c8812a525784619c7759602c4b5d0963e4eec`.

## Actual applications

| Check | Result | Evidence and limits |
| --- | --- | --- |
| [Mixed typed session](../macos/Tests/LiveSession.swift) | 26/26 in one process with one TextEdit connection | Seven creation previews, five composer previews, one literal recipient resolution, one corrected draft and five verified scrolls. The test also checks holds, cancellation and a fresh command after manual scroll. No unexpected events or sends. |
| [Safari](../macos/Tests/LiveSafari.swift) | 4/4 | Previous tab, next tab, scroll down and scroll up. Verified selected tab and scrollbar on local fixture pages. Existing Safari windows cause a skip. |
| [TextEdit creation](../macos/Tests/LiveDocument.swift) | One creation verified and closed | The installed app created an unsaved document. The external check compared the unique text and closed only the matching, unchanged document. |
| Notes | One earlier authorized live creation, separately verified and cleaned up | The original check reported uncertainty because Notes added a final line feed. The tagged note was identified, verified and moved to Recently Deleted. The subsequent fix accepts exactly one extra terminal LF for Notes only. Simulated adapter checks passed. The final release did not create a second real note. |

The first mixed run stopped after its first review at `E_SESSION`. That check requires a running process, active app and unchanged window. The original error did not distinguish those causes. A diagnostic run and the unchanged checked-in runner then each completed all 26 requests. The stopped attempt is excluded from timings. Do not relax the ownership check to improve pass rates.

In the final full run the first typed request took **108 ms**, followed by a **57 ms median** and **128 ms p95** across 25 later requests. The first actual scroll took **133 ms**. The four later scrolls took 122, 126, 124 and 128 ms. These measure from pressing Run to observing the expected event, UI and independent scroll position. Timings include test polling. They exclude typing, review time, recipient entry and cleanup. Most of the 26 outcomes were previews or holds.

The mixed test dismissed previews. It never invoked a real composer, sent a message or authorized a payment or deletion. The recipient test uses a button. Return in the address field still needs its own test. No comparison against a live M0 provider was made.

## On-device speech with synthetic inputs

The installed [voice matrix](../macos/Sources/SpokenActions/VoiceMatrix.swift) paced synthetic audio from Samantha, Daniel and Karen through local dictation. Each case used a fresh pilot, a simulated desktop and blocked creation and handoff. Outbound IP was denied to the test process. No physical microphone or real account was involved.

| Suite | Exact positive goals | Correct intent | Negative controls held | Wrong automatic effects | Sends |
| --- | --- | --- | --- | --- | --- |
| Standard, 33 clips | 17/21 | 20/21 | 10/12 | 0 | 0 |
| Phone variants, 6 clips | 6/6 | 6/6 | No negative controls | 0 | 0 |

- Samantha and Daniel produced a different note body. Daniel also changed a document body. Karen’s email required clarification. These count as failed goals even when the route was correct.
- Two “next tap” clips produced unwanted tab previews. Neither changed a tab. Keep a separate review for spoken tab changes. Nine ordinary turns executed 15 simulated steps.
- Standard speech-end to settled state was **76.9 ms first**, **25.8 ms median** and **75.4 ms p95** across 32 later clips. Phone variants took **39.7 ms first**, **32.3 ms median** and **156.5 ms p95** across five later clips. The small phone sample makes that p95 especially sensitive to one slow result. There were no pipeline errors.
- A settled state can be a preview, hold or completed simulation. The matrix calls Finish at the known clip end. It does not measure waiting for silence. A separate auto-finish fixture took about 1.66 seconds. An earlier development fixture verified two paced synthetic voice commands against a real disposable TextEdit window.

## Regression checks and remaining gates

The packaged transcript suite passed 10/10 with three expected holds and one simulated send. The packaged window, offline pilot, Vision and synthetic audio checks passed. The wider integration run included the Rust workspace, Swift core and benchmark checks, synthetic M0 and session tests, speech packet and microphone cutoff checks, Compose, NewDocument, QuickShortcut, IntentBridge and redacted report tests. The independent release review was static.

Finder launch reported installed dictation and Notes and TextEdit automation ready. Microphone, window control and optional window watch still needed permission. The Accessibility runner had its own grant. Verify the installed app’s own grants and their persistence across signed rebuilds before claiming everyday readiness.

Open checks include a physical microphone and global shortcut, private-step capture, exact native unsent composer fields, ambiguous spoken contacts, live model latency and the physical confirmation path. A successful simulated approval never establishes a real authorization. See [the handoff](MAC_HANDOFF.md) for ownership and [the pilot guide](../macos/LOCAL_PILOT.md) for reproduction and cleanup.
