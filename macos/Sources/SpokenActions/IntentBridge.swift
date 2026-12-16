import Darwin
import Foundation

private let startupTimeout = DispatchTimeInterval.seconds(2)

// Serial, synchronous use by the pilot and transcript runner.
final class IntentBridge {
    private let input = Pipe()
    private let output = Pipe()
    private var child: IntentChild?
    private enum BridgeError: Error { case unavailable }

    convenience init(path: String) throws {
        try self.init(path: path, replacement: nil)
    }

    fileprivate init(path: String, replacement: IntentReplacement?) throws {
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        guard !path.utf8.contains(0),
              fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw BridgeError.unavailable }

        // Own the PID until close so it cannot be recycled between checking
        // for exit and killing an unresponsive helper. Pass no environment.
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw BridgeError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw BridgeError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, input.fileHandleForReading.fileDescriptor, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              let executable = strdup(path) else { throw BridgeError.unavailable }
        defer { free(executable) }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, [executable, nil], [nil]) == 0
        else { throw BridgeError.unavailable }
        let process = IntentChild(pid)
        child = process
        replacement?.register(process)
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        // First launch can include macOS executable validation or Rosetta.
        // Complete a bounded, content-free handshake *before* accepting a
        // command. No user request is sent during startup or retried.
        _ = try exchange("pilot-v1\n", expectsReply: true, startup: true)
    }

    deinit { close() }

    func close() {
        guard let process = child else { return }
        child = nil
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        process.stop()
    }

    func newTarget() throws {
        _ = try exchange("new-target\n", expectsReply: false)
    }

    func assess(_ final: Final) throws -> String {
        guard child != nil, final.text.utf8.count <= 4096 else {
            close()
            throw BridgeError.unavailable
        }
        let timestamp = (final.speechEnd ?? final.received) / 1_000_000
        let text = final.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return try exchange("\(timestamp)\t\(text)\n", expectsReply: true)
    }

    private func exchange(_ line: String, expectsReply: Bool, startup: Bool = false) throws -> String {
        guard child != nil else { throw BridgeError.unavailable }
        let deadline = DispatchTime.now() + (startup ? startupTimeout : .milliseconds(100))
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        do {
            // No reply should be pending before a new request.
            var pending = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 0) == 0 else { throw BridgeError.unavailable }
            try Data(line.utf8).withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    guard DispatchTime.now() < deadline else { throw BridgeError.unavailable }
                    let n = write(writer, bytes.baseAddress! + offset, bytes.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 && errno == EAGAIN {
                        try wait(writer, Int16(POLLOUT), deadline)
                        continue
                    }
                    guard n > 0 else { throw BridgeError.unavailable }
                    offset += n
                }
            }
            guard DispatchTime.now() < deadline else { throw BridgeError.unavailable }
            guard expectsReply else { return "" }

            // Longest response is "navigate\n". Reject extra bytes, including
            // a second response, without ever building an unbounded line.
            var buffer = [UInt8](repeating: 0, count: 10)
            var reply = Data()
            while reply.count < 9 {
                try wait(reader, Int16(POLLIN), deadline)
                let n = read(reader, &buffer, buffer.count)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw BridgeError.unavailable }
                reply.append(contentsOf: buffer.prefix(n))
                if reply.contains(10) {
                    guard reply.last == 10, let scope = String(data: reply.dropLast(), encoding: .utf8),
                          (startup ? ["ready"] : ["hold", "cancel", "review", "prepare", "navigate"]).contains(scope),
                          DispatchTime.now() < deadline else { throw BridgeError.unavailable }
                    return scope
                }
            }
            throw BridgeError.unavailable
        } catch {
            // No request IDs. A late reply must never apply to another turn.
            close()
            throw error
        }
    }

    private func wait(_ fd: Int32, _ event: Int16, _ deadline: DispatchTime) throws {
        var descriptor = pollfd(fd: fd, events: event, revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { break }
            let ms = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
            let ready = poll(&descriptor, 1, Int32(ms))
            if ready < 0 && errno == EINTR { continue }
            guard ready == 1, descriptor.revents == event, DispatchTime.now() < deadline else { break }
            return
        }
        throw BridgeError.unavailable
    }
}

// A cancelled startup can stop the child without closing file descriptors
// under the worker's poll/read. Only the first stop may signal the PID.
private final class IntentChild: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?

    init(_ pid: pid_t) { self.pid = pid }

    func stop() {
        lock.withLock {
            guard let pid else { return }
            self.pid = nil
            kill(pid, SIGKILL)
            DispatchQueue.global().async {
                while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            }
        }
    }
}

// One worker per launch. The lock transfers exclusive use of the completed
// bridge to the caller, even if the main actor hasn't yielded since failure.
private final class IntentReplacement: @unchecked Sendable {
    enum State {
        case starting, warming(IntentChild), ready(IntentBridge), failed, closed
    }
    private let lock = NSLock()
    private var state = State.starting
    private let settled = DispatchGroup()
    private let deadline = DispatchTime.now() + startupTimeout

    init(path: String) {
        // Include scheduling and posix_spawn in the readiness bound. A process
        // registered after timeout or cancellation must never become active.
        settled.enter()
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: deadline) { [weak self] in self?.finish(nil) }
        queue.async { [self] in
            guard case .starting = lock.withLock({ state }) else { return }
            finish(try? IntentBridge(path: path, replacement: self))
        }
    }

    private func finish(_ bridge: IntentBridge?) {
        lock.withLock {
            switch state {
            case .starting, .warming:
                if let bridge, DispatchTime.now() < deadline {
                    state = .ready(bridge)
                } else {
                    if case .warming(let process) = state { process.stop() }
                    bridge?.close()
                    state = .failed
                }
                settled.leave()
            default: bridge?.close()
            }
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            settled.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
        }
    }

    func register(_ process: IntentChild) {
        lock.withLock {
            if case .starting = state { state = .warming(process) }
            else { process.stop() }
        }
    }

    func take() -> State {
        lock.withLock {
            let result = state
            if case .ready = result { state = .closed }
            return result
        }
    }

    func close() {
        lock.withLock {
            switch state {
            case .starting: settled.leave()
            case .warming(let process): process.stop(); settled.leave()
            case .ready(let bridge): bridge.close()
            default: break
            }
            state = .closed
        }
    }
}

@MainActor
final class PilotIntentBridge {
    private let path: String
    private var active: IntentBridge?
    private var replacement: IntentReplacement?
    private enum Failure: Error { case unavailable }

    init(path: String) throws {
        self.path = path
        active = try IntentBridge(path: path)
    }

    // The app window can open even when this executable is unavailable.
    // Synchronous callers and tests can still require a ready helper above.
    init(starting path: String) {
        self.path = path
        replacement = IntentReplacement(path: path)
    }

    // Observe only the current launch. Never trigger a new one, queue user
    // content or replay a request that arrived before the handshake.
    func waitForStartup() async -> Bool {
        guard let pending = replacement else { return active != nil }
        await pending.wait()
        guard !Task.isCancelled else { return false }
        guard pending === replacement else { return active != nil }
        guard case .ready(let bridge) = pending.take() else { return false }
        active = bridge
        replacement = nil
        return true
    }

    deinit { replacement?.close() }

    func close() {
        active?.close()
        active = nil
        replacement?.close()
        replacement = nil
    }

    func newTarget() throws {
        try perform { try $0.newTarget() }
    }

    func assess(_ final: Final) throws -> String {
        try perform { try $0.assess(final) }
    }

    private func perform<T>(_ exchange: (IntentBridge) throws -> T) throws -> T {
        if let replacement {
            switch replacement.take() {
            case .ready(let bridge):
                active = bridge
                self.replacement = nil
            case .failed:
                // Retry startup only on fresh demand. Discard this call too.
                self.replacement = IntentReplacement(path: path)
                throw Failure.unavailable
            default:
                throw Failure.unavailable
            }
        }
        guard let active else { throw Failure.unavailable }
        do { return try exchange(active) }
        catch {
            active.close()
            self.active = nil
            replacement = IntentReplacement(path: path)
            throw error
        }
    }
}
