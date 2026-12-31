import Foundation

/// The pieces of a reply as each wire format writes them, shared by whole and streamed replies.
package enum WireReply {
    /// A reply from its content blocks, kept whole to be sent back unchanged.
    package static func anthropicReply(content: [[String: Any]], paused: Bool, truncated: Bool = false) throws -> AgentReply {
        var text = ""
        var calls: [ToolCall] = []
        var kept: [[String: Any]] = []
        var ids: Set<String> = []
        for block in content {
            switch block["type"] as? String {
            case "text":
                text += block["text"] as? String ?? ""
            case "tool_use":
                guard !truncated, let call = anthropicCall(block), ids.insert(call.id).inserted else { continue }
                calls.append(call)
            default:
                // Thinking and anything newer: kept in the raw content and sent back unchanged.
                break
            }
            kept.append(block)
        }
        let raw = try JSONSerialization.data(withJSONObject: kept)
        return AgentReply(text: text, calls: calls, providerContent: raw, paused: paused,
                          truncated: truncated, droppedCalls: content.count - kept.count)
    }

    package static func anthropicCall(_ block: [String: Any]) -> ToolCall? {
        guard let id = block["id"] as? String, !id.isEmpty,
              let name = block["name"] as? String, !name.isEmpty,
              let input = block["input"] as? [String: Any],
              let arguments = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        else { return nil }
        return ToolCall(id: id, name: name, arguments: arguments)
    }

    /// Accept only a complete object (encoded or direct). In particular an absent
    /// argument is not an empty object, which would turn a cut-off clear into clear-all.
    package static func chatArguments(_ value: Any?) -> Data? {
        if let string = value as? String {
            let data = Data(string.utf8)
            guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
            return data
        }
        guard let object = value as? [String: Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// What a chat provider attached to a tool call, to go back with it.
    package static func extra(_ call: [String: Any]) -> Data? {
        guard let extra = call["extra_content"] as? [String: Any], !extra.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: extra, options: [.sortedKeys])
    }

    /// Check a chat message or delta before releasing any actions bundled with it.
    package static func checkChatRefusal(_ message: [String: Any], finishReason: String?) throws {
        let refusal = message["refusal"] as? String ?? ""
        if finishReason == "content_filter" || !refusal.isEmpty { throw ModelError.declined(refusal) }
    }

    /// A call from an item of OpenAI's Responses output. An item cut off part way is not one.
    package static func responsesCall(_ item: [String: Any]) -> ToolCall? {
        guard item["type"] as? String == "function_call", item["status"] == nil || item["status"] as? String == "completed",
              let id = item["call_id"] as? String, !id.isEmpty,
              let name = item["name"] as? String, !name.isEmpty,
              let arguments = chatArguments(item["arguments"]) else { return nil }
        return ToolCall(id: id, name: name, arguments: arguments)
    }

    /// An error reported inside a stream has a code instead of an HTTP status. The two that are
    /// handled differently get the status they have when the request itself is refused.
    package static func responsesError(_ error: [String: Any]?) -> ModelError {
        let code = error?["code"] as? String ?? ""
        let message = error?["message"] as? String ?? "The provider reported an error."
        switch code {
        case "context_length_exceeded": return .provider(status: 400, message: "\(message) (\(code))")
        case "rate_limit_exceeded": return .provider(status: 429, message: message)
        default: return .provider(status: 0, message: message)
        }
    }

    /// A whole reply of OpenAI's Responses format, from its last event or an unstreamed body.
    /// `streamed`: the items as they completed, for a last event that does not repeat them.
    package static func responsesReply(_ response: [String: Any], streamed: [[String: Any]] = [],
                                       released: [ToolCall] = []) throws -> AgentReply {
        let status = response["status"] as? String
        let reason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String
        if status == "failed" { throw responsesError(response["error"] as? [String: Any]) }
        if reason == "content_filter" { throw ModelError.declined("") }
        guard response["status"] == nil || status == "completed" || status == "incomplete" else { throw StepProblem.cutOff }
        let truncated = status == "incomplete"
        let whole = response["output"] as? [[String: Any]] ?? []
        let items = whole.isEmpty ? streamed : whole
        var text = ""
        var calls: [ToolCall] = []
        var proposed = 0
        var ids: Set<String> = []
        for item in items {
            switch item["type"] as? String {
            case "message":
                for part in item["content"] as? [[String: Any]] ?? [] {
                    if part["type"] as? String == "refusal" { throw ModelError.declined(part["refusal"] as? String ?? "") }
                    text += part["text"] as? String ?? ""
                }
            case "function_call":
                proposed += 1
                if let call = responsesCall(item), ids.insert(call.id).inserted { calls.append(call) }
            default:
                break
            }
        }
        // A damaged reply may acknowledge earlier actions but cannot skip a broken
        // step and run its successor. The transcript must match what actually ran.
        guard calls.starts(with: released) else { throw StepProblem.cutOff }
        if truncated || calls.count != proposed { calls = released }
        // Reasoning goes back only with everything that followed it. With a part cut off or left
        // out, the words and the whole calls go back on their own.
        let intact = !truncated && calls.count == proposed && !(calls.isEmpty && text.isEmpty)
        return AgentReply(text: text, calls: calls,
                          providerContent: intact ? try JSONSerialization.data(withJSONObject: items) : nil,
                          truncated: truncated, droppedCalls: proposed - calls.count)
    }
}

/// Builds a reply from OpenAI's Responses stream. Each item (reasoning, words, a tool call)
/// arrives whole when it is done, so a call is released then and never from its pieces.
package struct ResponsesStreamReader {
    private var names: [Int: String] = [:]
    private var json: [Int: String] = [:]
    private var items: [Int: [String: Any]] = [:]
    private var text = ""
    private var ids: Set<String> = []
    private var released: [ToolCall] = []
    private var brokenCall = false
    private var last: AgentReply?
    /// The provider said the reply is over.
    package var stopped: Bool { last != nil }

    package init() {}

    package mutating func take(_ event: [String: Any]) throws -> [StepEvent] {
        guard !stopped else { return [] }
        let index = event["output_index"] as? Int ?? 0
        switch event["type"] as? String {
        case "response.output_item.added":
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "function_call",
                  let name = item["name"] as? String else { return [] }
            names[index] = name
            return [.callOpened(name: name)]
        case "response.function_call_arguments.delta":
            guard let name = names[index], let piece = event["delta"] as? String else { throw StepProblem.cutOff }
            json[index, default: ""] += piece
            return [.callArguments(name: name, json: json[index] ?? "")]
        case "response.output_text.delta":
            text += event["delta"] as? String ?? ""
            return [.text(text)]
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any], items[index] == nil else { throw StepProblem.cutOff }
            items[index] = item
            guard item["type"] as? String == "function_call", !brokenCall else { return [] }
            guard let call = WireReply.responsesCall(item), ids.insert(call.id).inserted else {
                brokenCall = true
                return []
            }
            released.append(call)
            return [.callClosed(call)]
        case "response.completed", "response.incomplete", "response.failed":
            guard var response = event["response"] as? [String: Any] else { throw StepProblem.cutOff }
            if event["type"] as? String == "response.failed" {
                throw WireReply.responsesError(response["error"] as? [String: Any])
            }
            if event["type"] as? String == "response.incomplete", response["status"] as? String != "failed" {
                response["status"] = "incomplete"
            }
            // Some servers send all or part of the output only at completion. The
            // transcript must describe exactly the actions that were handed off.
            let reply = try WireReply.responsesReply(response, streamed: items.keys.sorted().compactMap { items[$0] },
                                                     released: released)
            guard !brokenCall || reply.calls.count == released.count else { throw StepProblem.cutOff }
            last = reply
            return reply.calls.dropFirst(released.count).map(StepEvent.callClosed)
        case "error":
            throw WireReply.responsesError(event["error"] as? [String: Any] ?? event)
        default:
            return []
        }
    }

    package func reply() throws -> AgentReply {
        guard let last else { throw StepProblem.cutOff }
        return last
    }
}

/// Builds a Claude reply from its stream of events (Anthropic's server-sent events), block by
/// block, exactly as the API would have returned it whole: thinking blocks with empty text and
/// their signatures included, since they must go back unchanged.
package struct AnthropicStreamReader {
    private var blocks: [Int: [String: Any]] = [:]

    package init() {}
    private var json: [Int: String] = [:]
    /// Blocks that have ended.
    private var closed: Set<Int> = []
    /// Tool blocks whose arguments did not parse (cut off by the length limit): left out.
    private var broken: Set<Int> = []
    private var stopReason: String?
    private var ids: Set<String> = []
    // A block can end just before max_tokens with an empty placeholder input.
    // Keep only the last call pending until the next block or the stop reason.
    private var pending: (index: Int, call: ToolCall)?

    private mutating func releasePending() -> [StepEvent] {
        guard let pending else { return [] }
        self.pending = nil
        if stopReason == "max_tokens" {
            broken.insert(pending.index)
            return []
        }
        return [.callClosed(pending.call)]
    }
    /// The message has ended.
    package private(set) var stopped = false

    package mutating func take(_ event: [String: Any]) throws -> [StepEvent] {
        switch event["type"] as? String {
        case "content_block_start":
            guard let index = event["index"] as? Int, blocks[index] == nil,
                  let block = event["content_block"] as? [String: Any] else { throw StepProblem.cutOff }
            var events = releasePending()
            blocks[index] = block
            if block["type"] as? String == "tool_use", let name = block["name"] as? String {
                json[index] = ""
                events.append(.callOpened(name: name))
            }
            if block["type"] as? String == "server_tool_use" { json[index] = "" }
            return events
        case "content_block_delta":
            guard let index = event["index"] as? Int, var block = blocks[index],
                  !closed.contains(index), let delta = event["delta"] as? [String: Any] else { throw StepProblem.cutOff }
            var events: [StepEvent] = []
            switch delta["type"] as? String {
            case "text_delta":
                block["text"] = (block["text"] as? String ?? "") + (delta["text"] as? String ?? "")
                blocks[index] = block
                events.append(.text(text))
            case "input_json_delta":
                guard let piece = delta["partial_json"] as? String else { throw StepProblem.cutOff }
                let soFar = (json[index] ?? "") + piece
                json[index] = soFar
                if block["type"] as? String == "tool_use", let name = block["name"] as? String {
                    events.append(.callArguments(name: name, json: soFar))
                }
            case "thinking_delta":
                block["thinking"] = (block["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
                blocks[index] = block
            case "signature_delta":
                block["signature"] = delta["signature"] as? String ?? ""
                blocks[index] = block
            case "citations_delta":
                if let citation = delta["citation"] {
                    block["citations"] = (block["citations"] as? [Any] ?? []) + [citation]
                    blocks[index] = block
                }
            default:
                break
            }
            return events
        case "content_block_stop":
            guard let index = event["index"] as? Int, var block = blocks[index] else { return [] }
            guard closed.insert(index).inserted else { return [] }
            if let soFar = json[index], !soFar.isEmpty {
                // Arguments that do not parse were cut off (a block still ends when the length
                // limit stops the reply): the call is never acted on with empty arguments, and
                // it is left out of what goes back.
                guard let input = try? JSONSerialization.jsonObject(with: Data(soFar.utf8)) as? [String: Any] else {
                    broken.insert(index)
                    return []
                }
                block["input"] = input
                blocks[index] = block
            }
            guard block["type"] as? String == "tool_use" else { return [] }
            guard let call = WireReply.anthropicCall(block), ids.insert(call.id).inserted else {
                broken.insert(index)
                return []
            }
            let events = releasePending()
            pending = (index, call)
            return events
        case "message_delta":
            let delta = event["delta"] as? [String: Any]
            if let reason = delta?["stop_reason"] as? String { stopReason = reason }
            // A decline is a normal reply with this stop reason, not an error status.
            if stopReason == "refusal" {
                let details = (delta?["stop_details"] as? [String: Any]) ?? (event["stop_details"] as? [String: Any])
                throw ModelError.declined(details?["explanation"] as? String ?? "")
            }
            return stopReason == nil ? [] : releasePending()
        case "message_stop":
            stopped = true
            return releasePending()
        case "error":
            let error = event["error"] as? [String: Any]
            throw ModelError.provider(status: 0, message: error?["message"] as? String ?? "The provider reported an error.")
        default:
            // The message's start, pings, and anything added later.
            return []
        }
    }

    /// The words of every text block so far.
    private var text: String {
        blocks.keys.sorted().compactMap { index in
            blocks[index].flatMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        }.joined()
    }

    package func reply() throws -> AgentReply {
        guard !blocks.isEmpty else { throw ModelError.unreadable }
        // Only whole blocks: a tool call cut off, or one that never ended, was not acted on, and
        // sent back it would be a call with no result.
        let kept = blocks.keys.sorted().filter { index in
            let type = blocks[index]?["type"] as? String ?? ""
            let isCall = type == "tool_use" || type == "server_tool_use"
            return !broken.contains(index) && (!isCall || (closed.contains(index) && pending?.index != index))
        }
        let content = kept.compactMap { blocks[$0] }
        var reply = try WireReply.anthropicReply(content: content, paused: stopReason == "pause_turn")
        reply.truncated = stopReason == "max_tokens"
        reply.droppedCalls += blocks.count - kept.count
        return reply
    }
}

/// Builds a chat-completions reply from its stream: the words, and each tool call put together
/// from the pieces of its arguments. Fragments of different indexes can interleave.
/// Calls are told apart by their `index`, and also by a new id or name under the same
/// index: some servers (Ollama, Gemini's compatible endpoint) send each call whole in a chunk of
/// its own, every one at index 0 or with no index.
package struct ChatStreamReader {
    private struct Call {
        var id: String?
        var name = ""
        var arguments = ""
        var object: Data?
        var extra: Data?
        var opened = false
        var closed = false
        /// Its arguments were not JSON when it closed: left out.
        var broken = false

        var parsed: Data? {
            guard !broken else { return nil }
            return object ?? WireReply.chatArguments(arguments)
        }
    }

    package init() {}

    private var text = ""
    /// The calls, by Wingsuit's own key, in the order they began.
    private var calls: [Int: Call] = [:]
    /// The key of the call each of the server's indexes currently stands for.
    private var keys: [Int: Int] = [:]
    private var nextKey = 0
    private var issuedIDs: Set<String> = []
    private var finishReason: String?
    /// The server said the reply is complete (a finish reason).
    package var ended: Bool { finishReason != nil }

    package mutating func take(_ event: [String: Any]) throws -> [StepEvent] {
        if let error = event["error"] as? [String: Any] {
            throw ModelError.provider(status: 0, message: error["message"] as? String ?? "The provider reported an error.")
        }
        guard !ended, let choice = (event["choices"] as? [[String: Any]])?.first else { return [] }
        // Some servers include the last tool fragments and finish reason in
        // the same event. Observe the length limit before releasing any calls.
        if let reason = choice["finish_reason"] as? String, !reason.isEmpty { finishReason = reason }
        var events: [StepEvent] = []
        let delta = choice["delta"] as? [String: Any] ?? [:]
        try WireReply.checkChatRefusal(delta, finishReason: finishReason)
        if let piece = delta["content"] as? String, !piece.isEmpty {
            text += piece
            events.append(.text(text))
        }
        for (position, entry) in ((delta["tool_calls"] as? [[String: Any]]) ?? []).enumerated() {
            let index = entry["index"] as? Int ?? position
            let function = entry["function"] as? [String: Any] ?? [:]
            let id = (entry["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let name = (function["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let bringsArguments: Bool = {
                guard let arguments = function["arguments"], !(arguments is NSNull) else { return false }
                return (arguments as? String).map { !$0.isEmpty } ?? true
            }()
            var key = keys[index]
            if let current = key, let call = calls[current] {
                // The same index, but another call: a different id or name, or a name with new
                // arguments for a call whose arguments are already whole. (A server that repeats
                // the name with every piece repeats it before the arguments are whole, or with
                // nothing after them.)
                let anotherID = id != nil && call.id != nil && id != call.id
                let anotherName = name != nil && !call.name.isEmpty && name != call.name
                let afterWhole = name != nil && bringsArguments && call.parsed != nil
                if anotherID || anotherName || afterWhole { key = nil }
            }
            if key == nil {
                // Index reuse retires that particular stream. Other indexes may
                // still receive more text, including the rest of a long email.
                if let old = keys[index], let previous = calls[old], !previous.closed, previous.parsed == nil {
                    calls[old]?.broken = true
                }
                let fresh = nextKey
                nextKey += 1
                events += close(final: false)
                calls[fresh] = Call()
                keys[index] = fresh
                key = fresh
            }
            guard let key, var call = calls[key], !call.closed else { continue }
            if let id, call.id == nil { call.id = id }
            // Some servers repeat the name with every piece: it is taken once.
            if let name, call.name.isEmpty { call.name = name }
            call.extra = call.extra ?? WireReply.extra(entry)
            if !call.opened, !call.name.isEmpty {
                call.opened = true
                events.append(.callOpened(name: call.name))
            }
            if let piece = function["arguments"] as? String {
                if !piece.isEmpty && call.object != nil { call.broken = true }
                call.arguments += piece
            } else if let object = function["arguments"], !(object is NSNull) {
                if !call.arguments.isEmpty || call.object != nil { call.broken = true }
                call.object = WireReply.chatArguments(object)
                if call.object == nil { call.broken = true }
            }
            calls[key] = call
            if call.opened { events.append(.callArguments(name: call.name, json: call.object.map { String(decoding: $0, as: UTF8.self) } ?? call.arguments)) }
        }
        if ended { events += end() }
        return events
    }

    /// Completes every call still open, at the end of the reply.
    package mutating func end() -> [StepEvent] {
        close(final: true)
    }

    private mutating func close(final: Bool) -> [StepEvent] {
        var events: [StepEvent] = []
        for index in calls.keys.sorted() {
            guard var call = calls[index], !call.closed else { continue }
            let arguments = call.parsed
            // Only the complete prefix can run early. Never let a later done
            // overtake a type_text call that is still receiving deltas.
            if !final && !call.broken && (arguments == nil || call.name.isEmpty) { break }
            call.closed = true
            let id = call.id ?? "call_\(index)"
            guard let arguments, !call.name.isEmpty, finishReason != "length", issuedIDs.insert(id).inserted else {
                call.broken = true
                calls[index] = call
                continue
            }
            calls[index] = call
            events.append(.callClosed(ToolCall(id: id, name: call.name, arguments: arguments, extra: call.extra)))
        }
        return events
    }

    package func reply() -> AgentReply {
        let done = calls.keys.sorted().compactMap { index -> ToolCall? in
            guard let call = calls[index], call.closed, let arguments = call.parsed else { return nil }
            return ToolCall(id: call.id ?? "call_\(index)", name: call.name, arguments: arguments, extra: call.extra)
        }
        return AgentReply(text: text, calls: done, providerContent: nil,
                          truncated: finishReason == "length", droppedCalls: calls.values.filter(\.broken).count)
    }
}
