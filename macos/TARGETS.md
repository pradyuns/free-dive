# Mac target evidence

CHA-17 currently runs against synthetic controls. Run `swift run --package-path macos FreeDiveMacCoreTests`. The checks create tagged mouse events in memory. They never post input, read a desktop, or authorize an action.

## Contract for CHA-13 integration

- Keep one serialized resolver per burst on the host input queue. Pin the root window, document and process lifetime. The host must derive a nonzero `processLifetime` token from trusted process launch evidence, verify it on every inventory read and reject missing evidence. A reused PID must get a new token and resolver. The synthetic reader supplies test tokens only. Refresh attached windows from trusted relationships, never from a shared PID alone. Return no inventory if focus, terminal detection or the active document is uncertain.
- Resolve the owner before AX lookup. Exclude only known click-through overlays. Use an application AX root for the pinned owner and verify the returned control belongs to that window and process. A nil point means keyboard focus. Use global top-left logical points for both drag endpoints. Control IDs must change on replacement, including identical labels.
- The injected lookup must enforce its own AX messaging timeout. The resolver rejects late replies but cannot preempt a blocked reader. Bound other readers too. The default uptime clock excludes sleep. Inject a continuous monotonic clock for live deadlines and invalidate pending evidence on sleep and wake. Run slow process and menu discovery outside the input queue and reject stale evidence.
- Require a trusted binding for the exact command and controls. A generic OK, Return or Send label is insufficient. Use immutable payload IDs for edits. Version every material change, including changes later reverted. Refuse incomplete evidence. Publish invalidations on focus, document, policy, intent or input changes even if a later snapshot looks identical.
- Only the Rust executor can authorize. A reversible effect still needs its safety checks. A commitment needs a separate physical confirmation tied to the command, targets, revision and intent. Revisions restart with each resolver, so also bind approval to the session, resolver instance and pinned process lifetime. Consume the matching evidence via `recheck` immediately before dispatch, with no intervening queue. Dispatch only `evidence.command`. Missing evidence stops the step.

## Interrupted drags

The rehearsal returns `.notStarted` before mouse-down. Before every move and the intended release, it rechecks the pinned scope, both endpoint controls and the command binding. After mouse-down it records exactly one mouse-up at the last point reached, including on takeover or drift. If no move occurred, cleanup releases at the source. Any interruption then means `.uncertain`. Stop the burst, verify the effect and require a fresh decision. Never automatically retry. Even `.completed` only describes the event sequence.

The host must latch interruption for the rest of the attempt and call `invalidate()` on every focus change, even if focus returns before the next check. Polling current focus alone can miss a transient change.

Keep live drags disabled until the host has a tested cancellation and single-release procedure for that app and interaction, including immediate takeover, intermediate points and a changed destination. Never replay the trace as live input. Mouse-up can click the source or drop onto another window. Neither Escape nor returning to the source guarantees cancellation. Revalidate the intended drop immediately before release and treat failed validation as an interruption.

Live AX, process inspection, app-specific bindings, physical takeover, paced input posting and effect verification remain unconnected. No Swift–Rust ABI is defined here.
