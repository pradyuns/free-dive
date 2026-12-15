import CoreAudio
import Foundation

public enum ListeningPermission: Sendable { case microphone, screen, accessibility }

package struct ListeningClock: Sendable {
    let ticks: @Sendable () -> UInt64
    let nanoseconds: @Sendable (UInt64) -> UInt64
    var now: UInt64 { nanoseconds(ticks()) }

    package init(ticks: @escaping @Sendable () -> UInt64,
                 nanoseconds: @escaping @Sendable (UInt64) -> UInt64) {
        self.ticks = ticks
        self.nanoseconds = nanoseconds
    }
}

/// Owned mono 16 kHz samples and first-sample host ticks, outside the render callback.
public typealias AudioReceiver = @Sendable (UInt64, [Int16]) -> Void

/// Thread-safe snapshots and registration-scoped cleanup. Publish revocation
/// immediately, including while main is busy. Never install callbacks for a
/// stopped registration, even when stop races startup.
public protocol ListeningInputs: AnyObject, Sendable {
    var permissions: Set<ListeningPermission> { get }
    @MainActor func observePermissions(_ id: UUID, _ callback: @escaping @Sendable () -> Void)
    /// Global top-left logical points. Return nil for synthetic or uncertain origin.
    func pointer() -> CGPoint?
    @MainActor func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver) throws
    /// Report terminal errors directly from the worker using this registration's callback.
    @MainActor func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver,
                                    onFailure: @escaping @Sendable (ListeningFailure) -> Void) throws
    /// May run on any thread, including inside receive or onFailure. Revoke the
    /// matching registration under lock, then enqueue cleanup on its serial
    /// worker. Never wait for that queue or mutate a converter during append.
    func stop(_ id: UUID)
}

public extension ListeningInputs {
    @MainActor func startMicrophone(_ id: UUID, _ receive: @escaping AudioReceiver,
                                    onFailure: @escaping @Sendable (ListeningFailure) -> Void) throws {
        try startMicrophone(id, receive)
    }
}

private final class PollTimer: @unchecked Sendable {
    // Dispatch sources support concurrent cancellation after activation.
    let source = DispatchSource.makeTimerSource(queue: DispatchQueue(
        label: "FreeDive.pointer", qos: .userInteractive))

    init(_ tick: @escaping @Sendable () -> Void) {
        source.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
        source.setEventHandler(handler: tick)
        source.activate()
    }
}

/// Single use. Explicit restart requires a new core handle.
@MainActor
public final class ListeningSession {
    public let app: String
    public let provider: String
    public let required: Set<ListeningPermission>
    public var running: Bool { delivery.active }
    public var failure: ListeningFailure? { delivery.failure }
    private var started = false
    private let inputs: any ListeningInputs
    private let delivery: ListeningDelivery
    private let clock: ListeningClock
    package typealias CancelTimer = @Sendable () -> Void
    private let schedule: (@escaping @Sendable () -> Void) -> CancelTimer

    public convenience init(app: String, provider: String, voice: Bool = false,
                            inputs: any ListeningInputs, sink: any ListeningSink) {
        self.init(app: app, provider: provider, voice: voice, inputs: inputs, sink: sink,
                  worker: DispatchQueue(label: "FreeDive.listening"),
                  clock: ListeningClock(ticks: { AudioGetCurrentHostTime() },
                                        nanoseconds: { AudioConvertHostTimeToNanos($0) })) { tick in
            let timer = PollTimer(tick)
            return { timer.source.cancel() }
        }
    }

    package init(app: String, provider: String, voice: Bool,
                 inputs: any ListeningInputs, sink: any ListeningSink,
                 worker: DispatchQueue, clock: ListeningClock,
                 schedule: @escaping (@escaping @Sendable () -> Void) -> CancelTimer) {
        self.app = app
        self.provider = provider
        required = voice ? [.screen, .accessibility, .microphone] : [.screen, .accessibility]
        self.inputs = inputs
        delivery = ListeningDelivery(worker: worker, sink: sink, inputs: inputs, required: required)
        self.clock = clock
        self.schedule = schedule
    }

    public func start() -> Bool {
        guard !started, !delivery.stopped else { return false }
        started = true
        guard !app.isEmpty, !provider.isEmpty, delivery.checkPermissions() else {
            stop()
            return false
        }
        inputs.observePermissions(delivery.id) { [weak delivery] in
            _ = delivery?.checkPermissions()
        }
        guard delivery.checkPermissions() else { return false }
        // A tap can stamp its first sample while startMicrophone is still
        // running. Keep the permission boundary strict even for jitter.
        let captureFrom = clock.now
        if required.contains(.microphone) {
            do {
                try inputs.startMicrophone(delivery.id) { [weak delivery, clock] time, samples in
                    guard let delivery, delivery.active, delivery.checkPermissions() else { return }
                    delivery.audio(clock.nanoseconds(time), samples, now: clock.now)
                } onFailure: { [weak delivery] reason in
                    delivery?.stop(reason)
                }
            } catch {
                delivery.stop(.capture)
                return false
            }
        }
        guard delivery.checkPermissions(), delivery.enable(captureFrom: captureFrom, now: clock.now) else { return false }
        let cancel = schedule { [weak delivery, inputs, clock] in
            guard let delivery, delivery.active, delivery.checkPermissions() else { return }
            let time = clock.now
            guard delivery.checkAudioDeadline(now: time),
                  let point = inputs.pointer(), delivery.checkPermissions() else { return }
            delivery.pointer(time, point, now: clock.now)
        }
        delivery.install(cancel)
        return running
    }

    public func stop() { delivery.stop() }
    deinit { delivery.stop() }
}
