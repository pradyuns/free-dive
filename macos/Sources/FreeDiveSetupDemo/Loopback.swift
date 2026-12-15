import Foundation
import Network

/// One short-lived IPv4 loopback listener. Paths containing codes are never logged.
@MainActor
final class Loopback {
    private let listener: NWListener
    private let (events, result) = AsyncThrowingStream<String, Error>.makeStream()
    private var timeout: Task<Void, Never>?
    private let expectedState: String
    private let readTimeout: Duration
    private var connections: [ObjectIdentifier: (connection: NWConnection, timer: Task<Void, Never>)] = [:]
    private var closed = false

    init(state: String, readTimeout: Duration = .seconds(5)) throws {
        expectedState = state
        self.readTimeout = readTimeout
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func close() {
        closed = true
        timeout?.cancel()
        listener.cancel()
        for entry in connections.values { retire(entry.connection) }
        result.finish(throwing: LoginFailure.invalid)
    }

    func start() async throws -> String {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = self.listener.port else { return self.close() }
                    self.result.yield("http://127.0.0.1:\(port.rawValue)/auth/callback")
                case .failed: self.close()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.closed, self.connections.count < 8 else { connection.cancel(); return }
                let deadline = self.readTimeout
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: deadline) } catch { return }
                    self?.retire(connection)
                }
                self.connections[ObjectIdentifier(connection)] = (connection, timer)
                connection.stateUpdateHandler = { [weak self, weak connection = connection] state in
                    switch state {
                    case .cancelled, .failed:
                        Task { @MainActor in
                            if let connection { self?.retire(connection) }
                        }
                    default: break
                    }
                }
                connection.start(queue: .main)
                self.read(connection, Data())
            }
        }
        listener.start(queue: .main)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(180)); self?.close() } catch {}
        }
        return try await receive()
    }

    func receive() async throws -> String {
        for try await value in events { return value }
        throw LoginFailure.invalid
    }

    private func retire(_ connection: NWConnection) {
        guard let entry = connections.removeValue(forKey: ObjectIdentifier(connection)) else { return }
        entry.timer.cancel()
        connection.cancel()
    }

    private func read(_ connection: NWConnection, _ prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] bytes, _, done, error in
            Task { @MainActor in
                guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
                guard let bytes, error == nil, prefix.count + bytes.count <= 16384 else {
                    self.retire(connection); return
                }
                let data = prefix + bytes
                guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if done { self.retire(connection) } else { self.read(connection, data) }
                    return
                }
                let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let request = lines[0].split(separator: " ")
                guard request.count == 3, request[0] == "GET", request[1].hasPrefix("/auth/callback?"),
                      let port = self.listener.port,
                      lines.contains(where: { $0.lowercased() == "host: 127.0.0.1:\(port.rawValue)" }) else {
                    self.retire(connection); return
                }
                // Route by state only. A matching denial must still reach the strict callback parser.
                let path = String(request[1])
                let states = URLComponents(string: path)?.queryItems?.filter { $0.name == "state" }
                let matches = states?.count == 1 && states?.first?.value == self.expectedState
                let status = matches ? "200 OK" : "400 Bad Request"
                let body = matches ? "Return to Free Dive to check sign-in." : "Invalid callback."
                let reply = "HTTP/1.1 \(status)\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\n\(body)"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                if matches { self.result.yield(path) }
            }
        }
    }
}
