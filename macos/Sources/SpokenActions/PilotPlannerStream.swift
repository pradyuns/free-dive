import Foundation

extension PilotPlanner {
    /// OpenRouter sends one data line per event. Keep incomplete lines and events
    /// private, including after a stop, until the HTTP body ends cleanly.
    struct Stream {
        private var byteCount = 0
        private var line = Data()
        private var pending: String?
        private var content = ""
        private var assistant = false
        private enum Phase { case receiving, stopped, usage, done }
        private var phase = Phase.receiving
        private(set) var firstContent: ContinuousClock.Instant?

        func accept(_ response: URLResponse) throws {
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.mimeType?.lowercased() == "text/event-stream",
                  http.expectedContentLength <= limit else { throw Fault.transport }
        }

        mutating func receive(_ byte: UInt8) throws {
            try Task.checkCancellation()
            guard byteCount < limit else { throw Fault.response }
            byteCount += 1
            guard byte == 10 else {
                line.append(byte)
                return
            }
            if line.last == 13 { line.removeLast() }
            guard !line.contains(13), let text = String(data: line, encoding: .utf8) else {
                throw Fault.response
            }
            line.removeAll(keepingCapacity: true)
            if text.isEmpty {
                if let pending {
                    try event(pending)
                    self.pending = nil
                }
            } else if !text.hasPrefix(":") {
                guard phase != .done, pending == nil, text.hasPrefix("data:") else { throw Fault.response }
                let value = text.dropFirst(5)
                pending = String(value.first == " " ? value.dropFirst() : value)
            }
        }

        private mutating func event(_ payload: String) throws {
            if payload == "[DONE]" {
                guard phase == .stopped || phase == .usage else { throw Fault.response }
                phase = .done
                return
            }
            guard !hasTrailingComma(payload),
                  let body = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  body["error"] == nil, let choices = body["choices"] as? [[String: Any]] else {
                throw Fault.response
            }
            if phase == .stopped, choices.isEmpty, body["usage"] is [String: Any] {
                phase = .usage
                return
            }
            guard phase == .receiving, choices.count == 1, let choice = choices.first,
                  let index = choice["index"] as? NSNumber, CFGetTypeID(index) != CFBooleanGetTypeID(),
                  index == 0, choice["error"] == nil, choice["message"] == nil,
                  let delta = choice["delta"] as? [String: Any],
                  ["tool_calls", "function_call", "refusal", "error"].allSatisfy({
                      delta[$0] == nil || delta[$0] is NSNull
                  }) else { throw Fault.response }
            if let role = delta["role"] {
                guard role as? String == "assistant" else { throw Fault.response }
                assistant = true
            }
            if let value = delta["content"], !(value is NSNull) {
                guard let fragment = value as? String else { throw Fault.response }
                if firstContent == nil, !fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    firstContent = .now
                }
                content += fragment
            }
            if let reason = choice["finish_reason"], !(reason is NSNull) {
                guard reason as? String == "stop" else { throw Fault.response }
                phase = .stopped
            }
        }

        // Foundation accepts trailing commas even with JSON5 disabled.
        private func hasTrailingComma(_ json: String) -> Bool {
            var quoted = false
            var escaped = false
            var comma = false
            for scalar in json.unicodeScalars {
                if quoted {
                    if escaped { escaped = false }
                    else if scalar == "\\" { escaped = true }
                    else if scalar == "\"" { quoted = false }
                } else {
                    switch scalar {
                    case "\t", "\n", "\r", " ": continue
                    case "\"": quoted = true
                    case "]", "}": if comma { return true }
                    default: break
                    }
                    comma = scalar == ","
                }
            }
            return false
        }

        func finish() throws -> [String] {
            guard phase == .done, line.isEmpty, pending == nil, assistant,
                  !hasTrailingComma(content),
                  let steps = try? JSONDecoder().decode([String].self, from: Data(content.utf8)),
                  steps.count <= 4, steps.allSatisfy(actions.contains) else { throw Fault.response }
            return steps
        }
    }
}
