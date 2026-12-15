# Selected-window capture and private handoff

CHA-16 is staged behind CHA-13. The host executable does not start live capture or upload images. No protocol changes are included.

## Integration contract

- Create a new SelectedWindowCapture for each explicit selection. Bind it to a trusted window ID, owner and process lifetime. Replace it if the process relaunches or the user changes scope. Never enumerate a display as a fallback.
- The host supplies a fresh, coherent scope and calls refreshPolicy on every transition, including changes that are reversed before the screenshot completes. Include all protected occluders, even those absent from the window-only pixels. Reject missing evidence. The reader must return nil or unknown for uncertain focus, tab, geometry or AX state. Raw AX labels and field values have no path into the packet.
- Supply global top-left points for the full selected window, masks, AX bounds and optional crop. The host checks the exact ScreenCaptureKit window, owner, geometry and scale. It rejects its own PID and disables child windows. This path requires macOS 14.2 or newer to explicitly disable child windows. Validate these assumptions on hardware before enabling it.
- Treat busy as backpressure. Reschedule a requested speech refresh after the active capture completes. Processed does not imply a deliverable frame. Each lane can consume an unchanged frame again only on a new scope or a speech refresh. Deduplication tracks local handoff, not provider acknowledgment.
- Call take at the point of handoff to each consumer. The host resamples policy there. The Swift gate clears pending prefill and upload when policy changes. The bridge must also invalidate already handed-off context, cancel provider work and recheck generation before use. Never persist raw pixels, AX values or encoded frames.

## Recovery

- A `skipped` attempt delivers neither lane. A Swift `CancellationError` or an invalid optional crop (empty, nonfinite, outside the window or over 2048 native pixels on either axis after outward rounding) discards the attempt. Retry with a fresh capture and a corrected or omitted crop. Never reuse an earlier queued image. Permission and policy checks still apply.
- A `blocked` capture clears pending work and requires explicit user resume followed by a fresh safe observation. Another private or uncertain observation cancels a pending resume. This covers failed reads, permission loss, unknown or private sensitivity, invalid scope, identity or geometry mismatches, and unclassified acquisition, raster or encoding errors. A moved window requires a matching new window snapshot and scope before retry. On macOS 14.0–14.1 capture stays unavailable even after resume.
- A coherent change to a different safe scope invalidates in-flight work even if the old scope returns. Start a new capture. A policy change cannot make an old ticket valid again.

## Local evidence

From the repository root, run the synthetic checks without screen permissions.

```sh
swift run --package-path macos FreeDiveMacCoreTests
swift build --package-path macos --product FreeDiveBench
python3 macos/Tests/capture.py "$(swift build --package-path macos --show-bin-path)/FreeDiveBench"
```

The core tests exercise the new color path. They compare encoded outputs with different content under a fractional mask, decode overview and native crop, check AX exclusion and simulate stale or unsafe histories. The eight-seed M0 run independently replays the older AppKit benchmark. Neither proves live ScreenCaptureKit, provider upload safety or production latency. On hardware, verify that desktop-independent capture excludes sheets, popovers and menus with child windows disabled, and that ScreenCaptureKit and AX agree on global top-left coordinates across displays. The signed-host run still needs real display transitions, live AX and tab classification, protected occluders, overlay exclusion and a check of both provider lanes.
