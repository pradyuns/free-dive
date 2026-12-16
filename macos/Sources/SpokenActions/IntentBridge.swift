import Darwin
import Foundation

// Serial, synchronous use by the pilot and transcript runner.
final class IntentBridge {
    private let input = Pipe()
    private let output = Pipe()
    private var child: pid_t?
    private enum BridgeError: Error { case unavailable }

    init(path: String) throws {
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
        child = pid
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        // First launch can include macOS executable validation or Rosetta.
        // Complete a bounded, content-free handshake *before* accepting a
        // command. No user request is sent during startup or retried.
        _ = try exchange("pilot-v1\n", expectsReply: true, startup: true)
    }

    deinit { close() }

    func close() {
        guard let pid = child else { return }
        child = nil
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        // The helper has no persistent state to flush. Never wait on the UI.
        kill(pid, SIGKILL)
        DispatchQueue.global().async {
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        }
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
        let deadline = DispatchTime.now() + .milliseconds(startup ? 2_000 : 100)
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
