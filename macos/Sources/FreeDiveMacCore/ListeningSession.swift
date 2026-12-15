import CoreAudio
import Foundation

public enum ListeningPermission: Sendable { case microphone, screen, accessibility }

/// Use the same conversion for the first sample's Core Audio host time and pointer polls.
package struct ListeningClock {
    let ticks: @MainActor () -> UInt64
    let nanoseconds: @Sendable (UInt64) -> UInt64

    package init(ticks: @escaping @MainActor () -> UInt64,
                 nanoseconds: @escaping @Sendable (UInt64) -> UInt64) {
        self.ticks = ticks
        self.nanoseconds = nanoseconds
    }
}

/// Feed owned mono 16 kHz samples from a capture worker, outside the render callback.
/// Supply the first sample's Core Audio host ticks and preserve the sample grid.
public typealias AudioReceiver = @Sendable (UInt64, [Int16]) -> Void

@MainActor
public protocol ListeningInputs: AnyObject, Sendable {
    var permissions: Set<ListeningPermission> { get }
    func observePermissions(_ callback: @escaping () -> Void)
    /// Global top-left logical points. Return nil for synthetic or uncertain origin.
    func pointer() -> CGPoint?
    func startMicrophone(_ receive: @escaping AudioReceiver) throws
    /// Unregister all callbacks, including after partial startup.
    func stop()
}

/// Single use. Explicit restart requires fresh inputs and a new core handle.
@MainActor
public final class ListeningSession {
    public let app: String
    public let provider: String
    public let required: Set<ListeningPermission>
    public private(set) var running = false
    private var ended = false
    private let inputs: any ListeningInputs
    private let delivery: ListeningDelivery
    private let clock: ListeningClock
    package typealias CancelTimer = @MainActor @Sendable () -> Void
    private let schedule: (@escaping @MainActor () -> Void) -> CancelTimer
    private var cancelTimer: CancelTimer?

    public convenience init(app: String, provider: String, voice: Bool = false,
                            inputs: any ListeningInputs, sink: any ListeningSink) {
        self.init(app: app, provider: provider, voice: voice, inputs: inputs, sink: sink,
                  worker: DispatchQueue(label: "FreeDive.listening"),
                  clock: ListeningClock(ticks: { AudioGetCurrentHostTime() },
                                        nanoseconds: { AudioConvertHostTimeToNanos($0) })) { tick in
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20))
            timer.setEventHandler { MainActor.assumeIsolated { tick() } }
            timer.activate()
            return { timer.cancel() }
        }
    }

    package init(app: String, provider: String, voice: Bool,
                 inputs: any ListeningInputs, sink: any ListeningSink,
                 worker: DispatchQueue, clock: ListeningClock,
                 schedule: @escaping (@escaping @MainActor () -> Void) -> CancelTimer) {
        self.app = app
        self.provider = provider
        required = voice ? [.screen, .accessibility, .microphone] : [.screen, .accessibility]
        self.inputs = inputs
        delivery = ListeningDelivery(worker: worker, sink: sink)
        self.clock = clock
        self.schedule = schedule
    }

    public func start() -> Bool {
        guard !ended, !running else { return false }
        guard !app.isEmpty, !provider.isEmpty, allowed else { stop(); return false }
        inputs.observePermissions { [weak self] in
            guard let self, !self.allowed else { return }
            self.stop()
        }
        guard !ended, allowed else { stop(); return false }
        if required.contains(.microphone) {
            do {
                try inputs.startMicrophone { [weak delivery, convert = clock.nanoseconds] time, samples in
                    delivery?.enqueue(.pcm(convert(time), samples))
                }
            } catch {
                stop()
                return false
            }
        }
        guard !ended, allowed else { stop(); return false }
        running = true
        delivery.enable()
        cancelTimer = schedule { [weak self] in self?.poll() }
        return true
    }

    private var allowed: Bool { required.isSubset(of: inputs.permissions) }

    private func poll() {
        guard running else { return }
        guard allowed else { stop(); return }
        if let point = inputs.pointer() { delivery.enqueue(.pointer(clock.nanoseconds(clock.ticks()), point)) }
    }

    public func stop() {
        guard !ended else { return }
        ended = true
        running = false
        delivery.stop()
        cancelTimer?()
        cancelTimer = nil
        inputs.stop()
    }

    deinit {
        guard !ended else { return }
        delivery.stop()
        Task { @MainActor [cancelTimer, inputs] in
            cancelTimer?()
            inputs.stop()
        }
    }
}
