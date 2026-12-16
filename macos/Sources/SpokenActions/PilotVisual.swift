import AppKit
import CryptoKit
import ScreenCaptureKit

/// Start only from an explicit selection. The caller owns focus/AX policy and
/// must stop on scope changes, even if the original window later returns.
@MainActor
final class PilotVisual {
    private enum Fault: Error { case unavailable, checkFailed }
    private static let freshness: Duration = .milliseconds(750)
    private var generation = 0
    private var monitor: Task<Void, Never>?
    private var guidance: VisualWatch?
    private var previous: SHA256.Digest?
    private var callback: (@MainActor (Bool) -> Void)?

    init() {}

    func stop() {
        generation += 1
        monitor?.cancel()
        monitor = nil
        guidance?.stop()
        guidance = nil
        callback = nil
        previous = nil
    }

    func start(pid: pid_t, windowID: CGWindowID,
               phrase: String? = nil,
               onGuidance: @escaping @MainActor (VisualGuidance) -> Void = { _ in },
               validate: @escaping @MainActor () async -> Bool,
               onChange: @escaping @MainActor (Bool) -> Void) async throws {
        try Task.checkCancellation()
        stop()
        let session = generation
        callback = onChange
        do {
            guard #available(macOS 14.2, *), !Task.isCancelled,
                  Self.valid(pid, windowID), await validate() else { throw Fault.unavailable }
            try requireCurrent(session)
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard session == generation, !Task.isCancelled,
                  let window = content.windows.first(where: {
                      $0.windowID == windowID && $0.owningApplication?.processID == pid &&
                      $0.owningApplication?.bundleIdentifier == "com.apple.TextEdit" &&
                      $0.isOnScreen && $0.windowLayer == 0
                  }) else { throw Fault.unavailable }

            let filter = SCContentFilter(desktopIndependentWindow: window)
            let size = window.frame.size
            guard size.width >= 1, size.height >= 1, size.width.isFinite, size.height.isFinite
            else { throw Fault.unavailable }
            if let query = phrase?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
                guidance = VisualWatch(phrase: query, freshness: Self.freshness, validate: {
                    guard await validate(), !Task.isCancelled else { return false }
                    return Self.valid(pid, windowID)
                }, publish: onGuidance, lost: { [weak self] in self?.lost(session) })
            }
            let scale = guidance == nil ? min(1, 640 / max(size.width, size.height))
                                        : min(2, 1440 / max(size.width, size.height))
            let config = SCStreamConfiguration()
            config.width = max(1, Int(size.width * scale))
            config.height = max(1, Int(size.height * scale))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.includeChildWindows = false

            // Establish a baseline before reporting successful startup.
            try await sample(session, pid, windowID, filter, config, validate)
            try requireCurrent(session)
            monitor = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(150))
                        guard let self else { return }
                        try await self.sample(session, pid, windowID, filter, config, validate)
                    }
                } catch {
                    self?.lost(session)
                }
            }
        } catch {
            guard session == generation, !Task.isCancelled else {
                if session == generation { stop() }
                throw CancellationError()
            }
            lost(session)
            throw Fault.unavailable
        }
    }

    private static func valid(_ pid: pid_t, _ id: CGWindowID) -> Bool {
        guard pid > 0, id != kCGNullWindowID, CGPreflightScreenCaptureAccess(),
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              rows.count == 1, let row = rows.first else { return false }
        return row[kCGWindowOwnerPID as String] as? pid_t == pid &&
            row[kCGWindowNumber as String] as? CGWindowID == id &&
            row[kCGWindowIsOnscreen as String] as? Bool == true &&
            row[kCGWindowLayer as String] as? Int == 0
    }

    private func requireCurrent(_ session: Int) throws {
        guard generation == session, !Task.isCancelled else { throw Fault.unavailable }
    }

    private func sample(_ session: Int, _ pid: pid_t, _ id: CGWindowID,
                        _ filter: SCContentFilter, _ config: SCStreamConfiguration,
                        _ validate: @MainActor () async -> Bool) async throws {
        try requireCurrent(session)
        guard await validate() else { throw Fault.unavailable }
        try requireCurrent(session)
        guard Self.valid(pid, id) else { throw Fault.unavailable }
        let began = ContinuousClock.now
        // ScreenCaptureKit may finish after cancellation or never return.
        let deadline = Task { [weak self] in
            try await Task.sleep(until: began.advanced(by: Self.freshness), clock: .continuous)
            try Task.checkCancellation()
            self?.lost(session)
        }
        defer { deadline.cancel() }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try requireCurrent(session)
        guard image.width == config.width, image.height == config.height,
              await validate() else { throw Fault.unavailable }
        try requireCurrent(session)
        guard Self.valid(pid, id) else { throw Fault.unavailable }
        let hash = try Self.digest(image)
        let changed = hash != previous
        try accept(hash, session: session, age: began.duration(to: .now))
        try requireCurrent(session)
        if changed { guidance?.submit(image, began: began) }
    }

    // Normalize row padding and color format before comparing pixels.
    private static func digest(_ image: CGImage) throws -> SHA256.Digest {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: 4 * image.width,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = ctx.data else { throw Fault.unavailable }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return withExtendedLifetime(ctx) {
            SHA256.hash(data: Data(bytesNoCopy: bytes, count: ctx.bytesPerRow * ctx.height, deallocator: .none))
        }
    }

    private func accept(_ digest: SHA256.Digest, session: Int, age: Duration) throws {
        try requireCurrent(session)
        guard age <= Self.freshness else { throw Fault.unavailable }
        let old = previous
        previous = digest
        if let old, old != digest { callback?(true) }
    }

    private func lost(_ session: Int) {
        guard session == generation else { return }
        let notify = callback
        stop()
        notify?(false)
    }

    static func check() throws {
        guard let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                  bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Fault.checkFailed }
        func frame(_ value: CGFloat) throws -> SHA256.Digest {
            ctx.setFillColor(red: value, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            guard let image = ctx.makeImage() else { throw Fault.checkFailed }
            return try digest(image)
        }
        let a = try frame(0), b = try frame(1)
        let visual = PilotVisual()
        var events: [Bool] = []
        visual.callback = { events.append($0) }
        let first = visual.generation
        for value in [a, a, b, b] { try visual.accept(value, session: first, age: .zero) }
        guard events == [true] else { throw Fault.checkFailed }
        do {
            try visual.accept(a, session: first, age: .seconds(1))
            throw Fault.checkFailed
        } catch Fault.unavailable { visual.lost(first) }
        guard visual.previous == nil, visual.callback == nil else { throw Fault.checkFailed }
        visual.callback = { events.append($0) }
        try visual.accept(a, session: visual.generation, age: .zero)
        do {
            try visual.accept(b, session: first, age: .zero)
            throw Fault.checkFailed
        } catch Fault.unavailable { visual.lost(first) }
        guard events == [true, false], visual.previous == a else { throw Fault.checkFailed }
        visual.stop()
        guard visual.previous == nil, visual.callback == nil else { throw Fault.checkFailed }
    }
}
