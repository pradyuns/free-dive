import AppKit
import SwiftUI

@MainActor
func checkPilot(_ bridge: String, vision: Bool = true) async throws {
    try await checkHelperLaunch(bridge)
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: log) }
    let model = try Pilot(path: bridge, log: log)
    model.choose(.sample)
    // Stop synchronously before the permission task can run. No device access.
    model.listen()
    model.stop()
    await Task.yield()
    precondition(!model.startingMic && !model.listening && !model.busy && !model.checkingAccess)
    func run(_ text: String) async throws {
        try await Task.sleep(for: .milliseconds(2))
        model.command = text
        model.submit()
    }
    try await run("Draft a message to Alice saying secret phrase")
    precondition(model.message == Message(thread: "alice", body: "secret phrase"))
    precondition(!model.review && model.sent == nil)
    try await run("Send a message to Ben saying hello")
    precondition(model.review && model.sent == nil)
    let old = model.turn
    model.approve()
    try await run("Send a message to Alice saying thank you")
    try await Task.sleep(for: .milliseconds(360))
    precondition(model.sent == nil && model.review)
    model.accept("Send a message to Ben saying stale", for: old)
    precondition(model.message.thread == "alice" && model.review)
    model.stop()
    model.approve()
    precondition(!model.review && model.sent == nil)
    try await run("Send a message to Sam saying hello")
    precondition(!model.review && model.sent == nil && model.message.thread == "alice")
    try await run("Send a message to Ben saying hello")
    model.approve()
    model.stop()
    try await Task.sleep(for: .milliseconds(360))
    precondition(model.sent == nil)
    try await run("Send a message to Alice saying thank you")
    model.approve()
    model.approve()
    try await Task.sleep(for: .milliseconds(420))
    precondition(model.sent == Message(thread: "alice", body: "thank you") && model.sendCount == 1 && !model.review)
    model.markIssue()
    model.markIssue()
    let data = try String(contentsOf: log, encoding: .utf8)
    for value in ["secret", "hello", "alice", "ben", "thank you"] { precondition(!data.lowercased().contains(value)) }
    precondition(data.components(separatedBy: "flagged").count == 2)
    precondition(data.contains("stale") && data.contains("simulated"))
    if let output = ProcessInfo.processInfo.environment["FD_PILOT_RENDER"] {
        model.choose(.notes)
        try await run("Create a note saying pick up coffee")
        let view = NSHostingView(rootView: PilotView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        view.frame = CGRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("render") }
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
    }
    model.shutdown()
    try await checkDesktop(bridge)
    try await checkMicrophoneEndpoint()
    if vision { try await PilotVisual.checkVision() }
    try await checkUnifiedRequests(bridge)
    try await checkShortcutRouting(bridge)
    print("Connected workflow, interruption, stale result, one-shot approval and log checks passed")
}

@MainActor
private func checkHelperLaunch(_ path: String) async throws {
    for healthy in [false, true] {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pilot = try Pilot(path: healthy ? path : log.path + "-missing", log: log, warmInBackground: true)
        defer { pilot.shutdown(); try? FileManager.default.removeItem(at: log) }
        guard pilot.startingHelper else { throw Failure("Startup blocked the caller") }
        let limit = ContinuousClock.now + .seconds(3)
        while pilot.startingHelper && .now < limit { try await Task.sleep(for: .milliseconds(2)) }
        guard !pilot.startingHelper, !pilot.hasPendingWork else { throw Failure("Startup failed to settle") }
        pilot.command = "Create a note saying hello"
        pilot.submit()
        guard (pilot.pendingText == "hello") == healthy,
              (pilot.reviewID != nil) == healthy, pilot.sendCount == 0 else {
            throw Failure("First command did not respect helper readiness")
        }
    }
}

@MainActor
func checkAudioPilot(_ bridge: String) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = try Pilot(path: bridge, log: dir.appendingPathComponent("events.jsonl"))
    defer { model.shutdown() }
    model.choose(.sample)
    let target = TestSurface()
    for (i, request) in ["Draft a message to Alice saying see you soon", "Send a message to Ben saying hello", "Scroll down"].enumerated() {
        let clip = try DictationClip(request, directory: dir, index: i)
        let mic = Microphone()
        let result = Task { try await mic.recognize() }
        let samples = clip.samples.prefix(Int(clip.endNs / 62500))
        for offset in stride(from: 0, to: samples.count, by: 511) {
            try await Task.sleep(for: .milliseconds(32))
            // Device presentation times jitter even when the PCM is contiguous.
            let jitter = (offset / 511).isMultiple(of: 2) ? 0 : 4
            mic.replay(Array(samples[offset..<min(offset + 511, samples.count)]), offset: offset + jitter)
        }
        let end = now()
        mic.finish()
        mic.replay([0], offset: 0) // A callback after release must be ignored.
        let text = try await result.value
        if i == 2 {
            model.choose(.textEdit)
            model.attach(target, state: await target.inspect(), kind: .textEdit)
            model.accept(text, for: model.turn, voice: true)
            let endTime = ContinuousClock.now + .seconds(2)
            while model.busy && ContinuousClock.now < endTime { try await Task.sleep(for: .milliseconds(1)) }
            let actions = await target.actions
            guard actions == [.down], model.connection?.position == 0.55, !model.busy else {
                throw Failure("Synthetic speech navigation failed")
            }
            print("Speech to verified simulated scroll ms after finish", ms(now()-end))
            continue
        }
        model.accept(text, for: model.turn, voice: true)
        let expected = i == 0 ? Message(thread: "alice", body: "see you soon") : Message(thread: "ben", body: "hello")
        guard model.message == expected, model.review == (i == 1), model.sendCount == 0 else {
            throw Failure("Synthetic outcome mismatch at turn " + String(i))
        }
        print("Turn", i, "verified ms after finish", ms(now()-end))
        model.stop()
    }
    let bad = Microphone()
    bad.replay([Int16](repeating: 0, count: 320), offset: 0)
    bad.replay([Int16](repeating: 0, count: 320), offset: 640)
    bad.finish()
    let unexpected = try? await bad.recognize()
    let fault = await bad.failureReason()
    precondition(unexpected == nil && fault == .gap)
    let duplicate = Microphone()
    duplicate.replay([Int16](repeating: 0, count: 320), offset: 0)
    duplicate.replay([Int16](repeating: 0, count: 320), offset: 0)
    let repeated = await duplicate.failureReason()
    precondition(repeated == .gap)
    print("Missing and repeated audio refused")
    try await checkVoiceRoutes(bridge, directory: dir)
}
