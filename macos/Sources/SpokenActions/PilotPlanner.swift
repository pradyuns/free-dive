import Foundation

/// The caller obtains consent for each request and verifies intent and target before acting.
enum PilotPlanner {
    enum Fault: Error { case input, transport, response }
    static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    static let limit = 16_384
    static let actions = ["scroll down", "scroll up", "next tab", "previous tab"]
    static let instruction = """
        Return only a JSON array of up to four strings in requested order. Use only these exact strings:
        "scroll down", "scroll up", "next tab", "previous tab". Return [] for uncertainty, unsupported
        requests, or requests needing more than four actions. Never include explanations or partial plans.
        """

    static func plan(request: String, model: String, key: String) async throws -> [String] {
        try await plan(request: request, model: model, key: key, transport: send)
    }

    static func plan(
        request: String, model: String, key: String,
        transport: @Sendable (URLRequest, inout Stream) async throws -> Void
    ) async throws -> [String] {
        try Task.checkCancellation()
        guard request.utf8.count <= 4096, !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...256).contains(model.utf8.count), (1...512).contains(key.utf8.count),
              model.utf8.allSatisfy({ (33...126).contains($0) }),
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Fault.input }

        var post = URLRequest(url: endpoint)
        post.httpMethod = "POST"
        post.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        post.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "stream": true, "max_tokens": 128,
            "provider": ["data_collection": "deny", "zdr": true],
            "messages": [["role": "system", "content": instruction], ["role": "user", "content": request]]
        ] as [String: Any])

        var stream = Stream()
        do {
            try await transport(post, &stream)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw error as? Fault ?? Fault.transport
        }
        try Task.checkCancellation()
        let steps = try stream.finish()
        try Task.checkCancellation()
        return steps
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static func send(_ request: URLRequest, stream: inout Stream) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        try stream.accept(response)
        for try await byte in bytes {
            try stream.receive(byte)
        }
    }
}
