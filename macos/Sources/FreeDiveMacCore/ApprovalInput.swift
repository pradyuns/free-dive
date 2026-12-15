import CoreGraphics

/// Filter for a future native panel's key handler. The host must establish
/// physical origin independently. Absence of our synthetic tag is insufficient.
public enum ApprovalInput {
    public static func acceptsTab(
        _ event: CGEvent,
        panelFocused: Bool,
        physicalOriginVerified: Bool,
        armedAt: CGEventTimestamp,
        syntheticTag: Int64
    ) -> Bool {
        physicalOriginVerified && isFreshTab(event, panelFocused: panelFocused, armedAt: armedAt,
                                              syntheticTag: syntheticTag)
    }

    static func isFreshTab(_ event: CGEvent, panelFocused: Bool, armedAt: CGEventTimestamp,
                           syntheticTag: Int64) -> Bool {
        let modifiers: CGEventFlags = [
            .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn
        ]
        return panelFocused
            && event.type == .keyDown && event.timestamp > armedAt
            && event.getIntegerValueField(.keyboardEventKeycode) == 48 // macOS Tab
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
            && event.flags.intersection(modifiers).isEmpty
            && !SyntheticEventTagging.isTagged(event, magicTag: syntheticTag)
    }
}
