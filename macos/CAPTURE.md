# Selected-window capture and private handoff

CHA-16 is staged behind CHA-13. The host executable does not start live capture or upload images. No protocol changes are included.

## Integration contract

- Create a new SelectedWindowCapture for each explicit selection. Bind it to a trusted window ID, owner and process lifetime. Replace it if the process relaunches or the user changes scope. Never enumerate a display as a fallback.
- The host supplies a fresh, coherent scope and calls refreshPolicy on every transition, including changes that are reversed before the screenshot completes. Include all protected occluders, even those absent from the window-only pixels. Reject missing evidence. The reader must return nil or unknown for uncertain focus, tab, geometry or AX state. Raw AX labels and field values have no path into the packet.
- Supply global top-left points for the full selected window, masks, AX bounds and optional crop. The host checks the exact ScreenCaptureKit window, owner, geometry and scale. It rejects its own PID and disables child windows. This path requires macOS 14.2 or newer to explicitly disable child windows. Validate these assumptions on hardware before enabling it.
- Treat busy as backpressure. Reschedule a requested speech refresh after the active capture completes. Processed does not imply a deliverable frame. Each lane can consume an unchanged frame again only on a new scope or a speech refresh. Deduplication tracks local handoff, not provider acknowledgment.
- Call take at the point of handoff to each consumer. The host resamples policy there. The Swift gate clears pending prefill and upload when policy changes. The bridge must also invalidate already handed-off context, cancel provider work and recheck generation before use. Never persist raw pixels, AX values or encoded frames.
- Private or uncertain steps clear the gate and latch capture off. Only a user resume followed by a fresh safe observation releases the latch. A failed read or permission loss requires a new resume.

## Local evidence

From the repository root, run the synthetic checks without screen permissions.

```sh
swift run --package-path macos FreeDiveMacCoreTests
swift build --package-path macos --product FreeDiveBench
python3 macos/Tests/capture.py "$(swift build --package-path macos --show-bin-path)/FreeDiveBench"
```

The core tests exercise the new color path. They compare encoded outputs with different content under a fractional mask, decode overview and native crop, check AX exclusion and simulate stale or unsafe histories. The eight-seed M0 run independently replays the older AppKit benchmark. Neither proves live ScreenCaptureKit, provider upload safety or production latency. The signed-host run still needs real display transitions, live AX and tab classification, protected occluders, overlay exclusion and a check of both provider lanes.
