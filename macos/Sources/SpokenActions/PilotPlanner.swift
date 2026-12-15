import Foundation

/// The caller obtains consent for each request and verifies intent and target before acting.
enum PilotPlanner {
    private enum Fault: Error { case input, transport, response }
    private static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private static let limit = 16_384
    private static let actions = ["scroll down", "scroll up", "next tab", "previous tab"]
    private static let instruction = """
        Return only a JSON array of up to four strings in requested order. Use only these exact strings:
        "scroll down", "scroll up", "next tab", "previous tab". Return [] for uncertainty, unsupported
        requests, or requests needing more than four actions. Never include explanations or partial plans.
        """

    static func plan(request: String, model: String, key: String) async throws -> [String] {
        try await plan(request: request, model: model, key: key, transport: send)
    }

    private static func plan(
        request: String, model: String, key: String,
        transport: @Sendable (URLRequest) async throws -> (Int, Data)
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
        post.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "stream": false, "max_tokens": 128,
            "provider": ["data_collection": "deny", "zdr": true],
            "messages": [["role": "system", "content": instruction], ["role": "user", "content": request]]
        ] as [String: Any])

        let result: (Int, Data)
        do {
            result = try await transport(post)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw Fault.transport
        }
        try Task.checkCancellation()
        let (status, data) = result
        guard status == 200, data.count <= limit,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["error"] == nil, let choices = body["choices"] as? [[String: Any]], choices.count == 1,
              let choice = choices.first, choice["finish_reason"] as? String == "stop", choice["error"] == nil,
              let message = choice["message"] as? [String: Any], message["role"] as? String == "assistant",
              ["tool_calls", "function_call", "refusal"].allSatisfy({ message[$0] == nil || message[$0] is NSNull }),
              let content = message["content"] as? String,
              let steps = try? JSONDecoder().decode([String].self, from: Data(content.utf8)),
              steps.count <= 4, steps.allSatisfy(actions.contains) else { throw Fault.response }
        return steps
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static func send(_ request: URLRequest) async throws -> (Int, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength <= limit else { throw Fault.transport }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < limit else { throw Fault.transport }
            data.append(byte)
        }
        return (http.statusCode, data)
    }

    static func check() async throws {
        let sample = "next tab\n\"scroll up\""
        @Sendable func reply(_ content: String, finish: String = "stop") throws -> Data {
            try JSONSerialization.data(withJSONObject: ["choices": [[
                "finish_reason": finish, "message": ["role": "assistant", "content": content]
            ]]])
        }
        let valid = try reply(#"["scroll down","scroll up","next tab","previous tab"]"#)
        let steps = try await plan(request: sample, model: "test/model", key: "fake-key") { post in
            precondition(post.url == endpoint && post.httpMethod == "POST")
            precondition(post.value(forHTTPHeaderField: "Authorization") == "Bearer fake-key")
            let body = try JSONSerialization.jsonObject(with: post.httpBody!) as! [String: Any]
            precondition(Set(body.keys) == ["model", "messages", "stream", "max_tokens", "provider"])
            precondition(body["model"] as? String == "test/model")
            precondition(body["messages"] as? [[String: String]] == [
                ["role": "system", "content": instruction], ["role": "user", "content": sample]
            ])
            return (200, valid)
        }
        precondition(steps == actions)
        let hold = try await plan(request: sample, model: "m", key: "k") { _ in (200, try reply("[]")) }
        precondition(hold.isEmpty)
        for (text, model, key) in [(" ", "m", "k"), (sample, "", "k"), (sample, "m", "k\r\nX: bad")] {
            do {
                _ = try await plan(request: text, model: model, key: key) { _ in preconditionFailure() }
                preconditionFailure()
            } catch Fault.input {}
        }
        for (status, data) in try [
            (302, valid), (401, valid), (200, Data()), (200, Data(repeating: 32, count: limit + 1)),
            (200, reply("[]", finish: "length")), (200, reply("next tab")), (200, reply("[1]")),
            (200, reply(#"["scroll up","send"]"#)), (200, reply(#"["next tab "]"#)),
            (200, reply(#"["next tab","next tab","next tab","next tab","next tab"]"#))
        ] {
            do {
                _ = try await plan(request: sample, model: "m", key: "k") { _ in (status, data) }
                preconditionFailure()
            } catch Fault.response {}
        }
        let cancelled = Task {
            try await plan(request: sample, model: "m", key: "k") { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return (200, valid)
            }
        }
        do {
            _ = try await cancelled.value
            preconditionFailure()
        } catch is CancellationError {}
    }
}
