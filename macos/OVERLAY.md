# Bloom on macOS

CHA-18 uses a local fixture until the signed host can supply trusted context and physical input evidence. From the repository root, run the native demo on macOS 14 or later.

```sh
swift run --package-path macos FreeDiveMacHost --overlay-demo
```

The demo shows a sample window and temporary desktop overlays. It uses no microphone, screen recording, Accessibility access, providers or real actions. Close the sample window to quit. The payment total and contact information are fixtures. No session cost is shown without usage evidence.

## Try the session

1. Choose **Annotate**. The click-through outline should follow the sample attachment area. Move the window and check that stale ink disappears. **Clarify** displays an ambiguous recipient without opening an approval.
2. Choose **Email** and **Review send**. The amber Bloom and an anchored panel should appear. Press a fresh Tab or click Send. Only a simulated result should appear. Try Message, Payment and Deletion. Review the recipient, amount or selected item before continuing.
3. Repeat with a held Tab, a modified Tab, a mouse release over the button after pressing elsewhere, Escape, loss of focus and a ten-second timeout. None should complete. Ordinary Tab navigation outside the panel must keep working.
4. Try **Take over**, **Private**, **Unverified** and **Stop**. No approval should survive. Stop hides the strip and removes ink. The sample window stays open for another run.
5. With two displays, move the sample window to a display left of or below the primary, then annotate again. Test the popover near both screen edges and disconnect the display during review. Check Reduce Motion with Bloom active.

## Automated checks

```sh
swift run --package-path macos FreeDiveMacCoreTests
swift run --package-path macos FreeDiveMacHost --overlay-check
node --test ui/overlay/overlay.test.mjs
```

The second command needs a Mac window server. It lays out native controls and runs the local renderer inside hidden WebKit panels. It checks each attached display, the CSP-loaded entry point, literal text, coordinate translation and clearing. No system input is posted. The developer modes load the checkout's ui/overlay directory. A signed release needs bundled resources.

## Before connecting the executor

- Keep model ink separate from trusted controls. Exclude all overlay windows from capture and hit testing using the live host's window scope. Never use the ink as evidence of a successful action.
- Supply host-resolved, bounded, non-secret summaries and a revision covering intent, target, recipient, content, selection, amount and policy. Refuse ambiguous targets and private fields. Do not truncate a distinguishing detail.
- The demo passes fixture origin. Even untagged synthetic input could advance the simulation. Fixture gestures can only yield a simulated result. The panel defaults to unverified origin. The production host must supply independent physical evidence, the actual injection tag and live takeover events.
- Pause the injection queue before presenting. Invalidate the request on takeover, correction, context change, focus loss or expiry. Only a physical approval can proceed to the executor's one-use nonce and fresh target check. Verify the effect independently before displaying completion. Never retry an uncertain commitment automatically.
