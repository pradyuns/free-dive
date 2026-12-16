import Foundation

extension PilotPlanner {
    static func check() async throws {
        let sample = "next tab\n\"scroll up\""
        let role = #"data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"# + "\n\n"
        let stop = #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"# + "\n\n"
        let usage = #"data: {"choices":[],"usage":{"total_tokens":42}}"# + "\n\n"
        let done = "data: [DONE]\n\n"
        @Sendable func fragment(_ text: String) throws -> String {
            let value = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
            return #"data: {"choices":[{"index":0,"delta":{"content":\#(value)}}]}"# + "\n\n"
        }
        @Sendable func feed(_ text: String, to stream: inout Stream) throws {
            for byte in text.utf8 { try stream.receive(byte) }
        }
        @Sendable func response(_ status: Int, _ type: String, _ length: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil,
                            headerFields: ["Content-Type": type, "Content-Length": String(length)])!
        }

        let start = ContinuousClock.now
        let steps = try await plan(request: sample, model: "test/model", key: "fake-key") { post, stream in
            precondition(post.url == endpoint && post.httpMethod == "POST")
            precondition(post.value(forHTTPHeaderField: "Authorization") == "Bearer fake-key")
            precondition(post.value(forHTTPHeaderField: "Accept") == "text/event-stream")
            let body = try JSONSerialization.jsonObject(with: post.httpBody!) as! [String: Any]
            precondition(Set(body.keys) == ["model", "messages", "stream", "max_tokens", "provider"])
            precondition(body["model"] as? String == "test/model" && body["stream"] as? Bool == true)
            precondition(body["max_tokens"] as? Int == 128)
            let provider = body["provider"] as! [String: Any]
            precondition(provider["zdr"] as? Bool == true && provider["data_collection"] as? String == "deny")
            precondition(body["messages"] as? [[String: String]] == [
                ["role": "system", "content": instruction], ["role": "user", "content": sample]
            ])
            try stream.accept(response(200, "text/event-stream; charset=utf-8", limit))
            try feed(": OPENROUTER PROCESSING\r\n\r\n" + role + fragment(" "), to: &stream)
            precondition(stream.firstContent == nil)
            try await Task.sleep(for: .milliseconds(10))
            try feed(fragment(#"["scroll do"#), to: &stream)
            let first = stream.firstContent!
            precondition((try? stream.finish()) == nil)
            try await Task.sleep(for: .milliseconds(40))
            try feed(fragment(#"wn","scroll up","next tab","previous tab"]"#) + stop, to: &stream)
            precondition((try? stream.finish()) == nil && stream.firstContent == first)
            try feed(usage + done, to: &stream)
            print("Synthetic planner first content \(start.duration(to: first))")
        }
        print("Synthetic planner validated plan \(start.duration(to: .now))")
        precondition(steps == actions)

        let empty = try fragment("[]")
        let valid = role + empty + stop + done
        let hold = try await plan(request: sample, model: "m", key: "k") { _, stream in
            try feed(valid.replacingOccurrences(of: "\n", with: "\r\n"), to: &stream)
        }
        precondition(hold.isEmpty)
        for (text, model, key) in [(" ", "m", "k"), (sample, "", "k"), (sample, "m", "k\r\nX: bad")] {
            do {
                _ = try await plan(request: text, model: model, key: key) { _, _ in preconditionFailure() }
                preconditionFailure()
            } catch Fault.input {}
        }
        for http in [response(302, "text/event-stream", 1), response(401, "text/event-stream", 1),
                     response(200, "application/json", 1), response(200, "text/event-stream", limit + 1)] {
            do {
                try Stream().accept(http)
                preconditionFailure()
            } catch Fault.transport {}
        }
        var invalid = [
            "", ":" + String(repeating: " ", count: limit - valid.utf8.count - 2) + "\n\n" + valid,
            valid.replacingOccurrences(of: "}]}", with: "},]}"), role + empty + stop, role + empty + done,
            empty + stop + done, String(valid.dropLast()), valid + empty, valid + done, valid + "data:",
            role + empty + stop + empty + done, role + empty + stop + stop + done,
            role + "data: {\n\n" + empty + stop + done, "data: {\"error\":{}}\n\n" + valid,
            valid.replacingOccurrences(of: "stop", with: "length"),
            valid.replacingOccurrences(of: "assistant", with: "user"),
            valid.replacingOccurrences(of: "\"index\":0", with: "\"index\":1"),
            valid.replacingOccurrences(of: "\"delta\":{}", with: "\"delta\":{\"refusal\":\"no\"}"),
            valid.replacingOccurrences(of: "\"delta\":{}", with: "\"delta\":{\"tool_calls\":[]}"),
        ]
        for text in ["next tab", "[1]", #"["next tab", ]"#, #"["scroll up","send"]"#, #"["next tab "]"#,
                     #"["next tab","next tab","next tab","next tab","next tab"]"#] {
            invalid.append(try role + fragment(text) + stop + done)
        }
        for text in invalid {
            do {
                _ = try await plan(request: sample, model: "m", key: "k") { _, stream in
                    try feed(text, to: &stream)
                }
                preconditionFailure()
            } catch Fault.response {}
        }
        do {
            _ = try await plan(request: sample, model: "m", key: "k") { _, stream in
                try feed(valid, to: &stream)
                throw URLError(.networkConnectionLost)
            }
            preconditionFailure()
        } catch Fault.transport {}
        for partial in [true, false] {
            let cancelled = Task {
                try await plan(request: sample, model: "m", key: "k") { _, stream in
                    try feed(partial ? role : valid, to: &stream)
                    withUnsafeCurrentTask { $0?.cancel() }
                    if partial { try stream.receive(10) }
                }
            }
            do {
                _ = try await cancelled.value
                preconditionFailure()
            } catch is CancellationError {}
        }
    }
}
