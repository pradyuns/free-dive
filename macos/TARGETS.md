# Mac target evidence

CHA-17 currently runs against synthetic controls. Run `swift run --package-path macos FreeDiveMacCoreTests`. The checks create tagged mouse events in memory. They never post input, read a desktop, or authorize an action.

## Contract for CHA-13 integration

- Keep one serialized resolver per burst on the host input queue. Pin a process lifetime, root window and document identity. Replace the resolver on relaunch. Refresh attached windows from trusted relationships, never from a shared PID alone. Return no inventory if focus, terminal detection or the active document is uncertain.
- Resolve the owner before AX lookup. Exclude only known click-through overlays. Use an application AX root for the pinned owner and verify the returned control belongs to that window and process. A nil point means keyboard focus. Use global top-left logical points for both drag endpoints. Control IDs must change on replacement, including identical labels.
- The injected lookup must enforce its own AX messaging timeout. The resolver rejects late replies but cannot preempt a blocked reader. Bound other readers too. Run slow process and menu discovery outside the input queue and reject stale evidence.
- Require a trusted binding for the exact command and controls. A generic OK, Return or Send label is insufficient. Use immutable payload IDs for edits. Version every material change, including changes later reverted. Refuse incomplete evidence. Publish invalidations on focus, document, policy, intent or input changes even if a later snapshot looks identical.
- Only the Rust executor can authorize. A reversible effect still needs its safety checks. A commitment needs a separate physical confirmation tied to the command, targets, revision and intent. Consume the matching evidence via recheck immediately before dispatch, with no intervening queue. Missing evidence stops the step.
- The drag rehearsal reports interruption and releases at the last simulated point. A real release can itself cause a drop. Never infer that cancellation undid an effect. Verify the outcome before retrying.

Live AX, process inspection, app-specific bindings, physical takeover, paced input posting and effect verification remain unconnected. No Swift–Rust ABI is defined here.
