import AppKit

extension PilotVisual {
    static func checkVision() async throws {
        enum Failure: Error { case render, recognition, cancellation }
        func render(_ points: [CGPoint]) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: 960, height: 540,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw Failure.render }
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: "Blue Harbor", attributes: [.font: NSFont.systemFont(ofSize: 34),
                                                    .foregroundColor: NSColor.black]))
            for point in points {
                ctx.textPosition = point
                CTLineDraw(line, ctx)
            }
            guard let frame = ctx.makeImage() else { throw Failure.render }
            return frame
        }
        let a = CGPoint(x: 36, y: 450), b = CGPoint(x: 690, y: 60)
        let cases: [([CGPoint], VisualGuidance)] = [
            ([a], .found(location: "top left")), ([a, b], .ambiguous(count: 2)),
            ([b], .found(location: "bottom right")), ([], .missing)
        ]
        for (points, expected) in cases {
            let image = try render(points)
            guard try await VisualRecognition.read(image, phrase: "blue harbor") == expected
            else { throw Failure.recognition }
        }
        let image = try render([a])
        @MainActor final class Observations {
            var events: [VisualGuidance] = []
            var losses = 0
        }
        let observed = Observations()
        func watch(_ validate: @escaping @MainActor () async -> Bool) -> VisualWatch {
            VisualWatch(phrase: "blue harbor", freshness: .seconds(10), validate: validate,
                        publish: { observed.events.append($0) }, lost: { observed.losses += 1 })
        }
        let changedScope = watch { false }
        changedScope.submit(image, began: .now)
        await changedScope.worker?.value
        guard observed.events == [.checking], observed.losses == 1 else { throw Failure.recognition }

        let stopped = watch { true }
        stopped.submit(image, began: .now)
        let work = stopped.worker
        stopped.stop()
        await work?.value
        guard observed.events == [.checking, .checking], observed.losses == 1 else { throw Failure.cancellation }

        observed.events = []
        let latest = watch { true }
        latest.submit(image, began: .now)
        latest.submit(try render([a, b]), began: .now)
        latest.submit(try render([b]), began: .now)
        await latest.worker?.value
        guard observed.events == [.checking, .found(location: "bottom right")], observed.losses == 1
        else { throw Failure.recognition }
        observed.events = []
        let stale = watch { true }
        stale.submit(image, began: .now.advanced(by: .seconds(-11)))
        await stale.worker?.value
        guard observed.events == [.checking], observed.losses == 2 else { throw Failure.recognition }

        let cancelled = Task { try await VisualRecognition.read(image, phrase: "blue harbor") }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure.cancellation
        } catch is CancellationError {}
    }
}
