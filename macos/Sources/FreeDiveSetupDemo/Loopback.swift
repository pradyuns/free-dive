import Foundation
import Network

/// One short-lived IPv4 loopback listener. Paths containing codes are never logged.
@MainActor
final class Loopback {
    private let listener: NWListener
    private let (events, result) = AsyncThrowingStream<String, Error>.makeStream()
    private var timeout: Task<Void, Never>?
    private var connections: [NWConnection] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func close() {
        timeout?.cancel()
        listener.cancel()
        for connection in connections { connection.cancel() }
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
                guard let self, self.connections.count < 8 else { connection.cancel(); return }
                self.connections.append(connection)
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

    private func read(_ connection: NWConnection, _ prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] bytes, _, done, error in
            Task { @MainActor in
                guard let self, let bytes, error == nil, prefix.count + bytes.count <= 16384 else {
                    connection.cancel(); return
                }
                let data = prefix + bytes
                guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if done { connection.cancel() } else { self.read(connection, data) }
                    return
                }
                let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let request = lines[0].split(separator: " ")
                guard request.count == 3, request[0] == "GET", request[1].hasPrefix("/auth/callback?"),
                      let port = self.listener.port,
                      lines.contains(where: { $0.lowercased() == "host: 127.0.0.1:\(port.rawValue)" }) else {
                    connection.cancel(); return
                }
                let reply = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\nReturn to Free Dive to check sign-in."
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                self.result.yield(String(request[1]))
            }
        }
    }
}
