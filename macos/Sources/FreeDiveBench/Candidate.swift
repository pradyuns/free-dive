import AppKit

enum SessionError: Error { case invalid, transport, unavailable }

enum SessionAction {
    case click(CGPoint), arrow(Direction), edit(Int, String)

    var kind: String {
        switch self {
        case .click: "click"
        case .arrow: "shortcut"
        case .edit: "type_text"
        }
    }
}

// Persistent private channel. Only the controlled fixture is rendered here.
// The child cannot submit an approval or write into the public event stream.
final class Candidate {
    private let child = Process()
    private let exited = DispatchSemaphore(value: 0)
    private let channel: FileHandle

    init(path: String) throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw SessionError.transport }
        let parent = sockets[0]
        channel = FileHandle(fileDescriptor: parent, closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        defer { try? peer.close() }
        var yes: Int32 = 1
        guard setsockopt(parent, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              fcntl(parent, F_SETFL, O_NONBLOCK) == 0
        else { throw SessionError.transport }
        child.executableURL = URL(fileURLWithPath: path)
        child.standardInput = peer
        child.standardOutput = peer
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [exited] _ in exited.signal() }
        try child.run()
    }

    func close() {
        try? channel.close()
        // EOF lets the adapter flush trace events written after its last reply.
        // Bound every wait, including cleanup of a child that ignores SIGTERM.
        guard exited.wait(timeout: .now() + .seconds(1)) == .timedOut, child.isRunning else { return }
        child.terminate()
        guard exited.wait(timeout: .now() + .milliseconds(250)) == .timedOut, child.isRunning else { return }
        kill(child.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + .seconds(1))
    }

    // Readiness can be stale. Keep the parent nonblocking and charge every
    // interruption and partial transfer to the original deadline for that phase.
    private func wait(for event: Int16, until deadline: UInt64) throws {
        var fd = pollfd(fd: channel.fileDescriptor, events: event, revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw SessionError.transport }
            let ready = poll(&fd, 1, Int32((deadline - now + 999_999) / 1_000_000))
            if ready < 0 && errno == EINTR { continue }
            guard ready == 1, fd.revents & event != 0, DispatchTime.now().uptimeNanoseconds < deadline
            else { throw SessionError.transport }
            return
        }
    }

    private func sendRequest(_ data: Data) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
        let socket = channel.fileDescriptor
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(for: Int16(POLLOUT), until: deadline)
                let sent = send(socket, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if sent < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                guard sent > 0 else { throw SessionError.transport }
                offset += sent
            }
        }
    }

    func request(_ input: [String: Any]) throws -> SessionAction {
        let token = UUID().uuidString
        var request = input
        request["token"] = token
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(10)
        try sendRequest(data)
        var response = Data()
        let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
        while response.last != 10 {
            try wait(for: Int16(POLLIN), until: deadline)
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = recv(channel.fileDescriptor, &chunk, 4096, 0)
            if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            guard count > 0, response.count + count <= 4096 else { throw SessionError.transport }
            response.append(contentsOf: chunk.prefix(count))
        }
        guard !response.dropLast().contains(10),
              let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              reply["token"] as? String == token else { throw SessionError.invalid }
        // JSON booleans also bridge to NSNumber. Never coerce one to a field index.
        for key in ["x", "y", "field"] {
            if let number = reply[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                throw SessionError.invalid
            }
        }
        let keys = Set(reply.keys)
        switch reply["action"] as? String {
        case "click":
            guard keys == ["token", "action", "x", "y"], let x = reply["x"] as? Double,
                  let y = reply["y"] as? Double else { throw SessionError.invalid }
            return .click(CGPoint(x: x, y: y))
        case "arrow":
            guard keys == ["token", "action", "direction"], let name = reply["direction"] as? String,
                  let direction = Direction(rawValue: name) else { throw SessionError.invalid }
            return .arrow(direction)
        case "edit":
            guard keys == ["token", "action", "field", "value"], let index = reply["field"] as? Int,
                  let value = reply["value"] as? String else { throw SessionError.invalid }
            return .edit(index, value)
        default: throw SessionError.invalid
        }
    }
}
