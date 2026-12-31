import Foundation
import Synchronization
import WingsuitKernel

extension ModelClient {
    /// Whether Anthropic's own web search may be offered: off for the rest of the run once the
    /// account turns it down.
    nonisolated(unsafe) private static var webSearchRefused = false
    /// Whether Muse turned down `parallel_tool_calls` (never tried live yet): off for the rest of
    /// the run if so.
    nonisolated(unsafe) private static var oneCallRefused = false

    /// Muse is asked for one tool call per reply, so it takes one Mac action at a time. Wingsuit
    /// runs one action per look at the screen, so any further calls in a reply would be wasted.
    static func asksOneCall(_ choice: ModelChoice) -> Bool {
        choice.provider == .meta && !oneCallRefused
    }

    /// The beta that lets a request say what happens to thinking whose conversation changed:
    /// dropped, not refused. Claude's history is append-only, so nothing should ever be dropped;
    /// this keeps a slip from turning into "turned the request down".
    static let thinkingBindingBeta = "thinking-binding-controls-2026-08-01"

    /// Whether the provider's own web search goes in the tools: only with Claude, and only when
    /// the owner chose built-in search over their browser (Settings).
    static func offersWebSearch(_ choice: ModelChoice) -> Bool {
        searchesOnItsOwn(choice) && SearchPlace.current == .builtIn
    }

    /// Whether the model can search the web on its own: Claude can, unless the account has
    /// turned it down this run.
    static func searchesOnItsOwn(_ choice: ModelChoice) -> Bool {
        choice.provider == .anthropic && choice.model.hasPrefix("claude-") && !webSearchRefused
    }

    /// Whether a step offers the provider's own search: as decided when the task began
    /// (`webSearch`), so the tools match the instructions on every step and Claude's request
    /// only ever grows, even when the owner or the model changes the setting meanwhile; and
    /// never once the account has turned it down.
    func searchesThisStep(allowed: Bool) -> Bool {
        allowedTools == nil && allowed && (webSearch ?? Self.offersWebSearch(choice)) && !Self.webSearchRefused
    }

    /// Models that think by default and check that the conversation before each thinking block is
    /// unchanged ("preserved thinking"): they take `block_binding`.
    static func checksThinking(_ model: String) -> Bool {
        ["claude-opus-5", "claude-sonnet-5", "claude-haiku-5", "claude-fable", "claude-mythos"]
            .contains { model.hasPrefix($0) }
    }
    /// The most a Claude step may write: one small action, or a short answer.
    static let anthropicStepTokens = 1024
    /// The room a Claude step gets when its reply did not fit in `anthropicStepTokens` (thinking,
    /// a long text to type, a drawing): the step is asked again once with this.
    static let anthropicRoomyStepTokens = 4096

    private enum RejectedHint: Error { case lowEffort }

    /// Cloud models that turned down low effort: asked without it for the rest of the run.
    private static let effortRefused = Mutex<Set<String>>([])

    /// Whether a step asks this model to think only a little: each step is one small decision,
    /// and a model left at its own default can take many times as long over it. (Claude has its
    /// own setting, `takesEffort`.)
    static func asksLowEffort(_ choice: ModelChoice) -> Bool {
        switch choice.provider {
        case .anthropic: false
        case .local: LMStudio.StepEffort.requestsLow(choice)
        case .openai, .gemini, .meta: effortRefused.withLock { !$0.contains(choice.model) }
        }
    }

    private static func effortTurnedDown(_ choice: ModelChoice) {
        if choice.provider == .local { LMStudio.StepEffort.refused(choice) }
        else { effortRefused.withLock { _ = $0.insert(choice.model) } }
    }

    /// Whether the body as sent asked for low effort, in either format.
    private static func sentLowEffort(_ body: Data?) -> Bool {
        guard let sent = body.flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else { return false }
        return sent["reasoning_effort"] as? String == "low" || (sent["reasoning"] as? [String: Any])?["effort"] as? String == "low"
    }

    /// A generic malformed request or context error must never trigger a replay.
    static func rejectsEffort(_ message: String) -> Bool {
        let words = message.lowercased().split { !$0.isLetter && $0 != "_" }.joined(separator: " ")
            .replacingOccurrences(of: "reasoning effort", with: "reasoning_effort")
        return words.contains(/\b(?:unknown|unrecognized|unsupported|unexpected|invalid|disallowed)(?: request)?(?: parameter| argument| field| option| key)?(?: supplied)? reasoning_effort\b/)
            || words.contains(/\breasoning_effort(?: parameter| field)?(?: is)? (?:not supported|unsupported|not allowed|unrecognized|unknown)\b/)
            || words.contains(/\b(?:does not support|doesn t support|cannot use)(?: the)?(?: parameter)? reasoning_effort\b/)
            || words.contains(/\bunsupported value low\b/)
            || words.contains(/\bthinking(?:_| )?(?:level|budget|config)?(?: \w+)? (?:is )?not (?:supported|enabled|available)\b/)
    }

    /// One step of a task: sends the transcript with the tools and streams the model's reply.
    /// Tool calls come out as soon as each one is complete; the whole reply comes last. Ending
    /// the stream early (the task stopped) cancels the request. `maxTokens` replaces Claude's
    /// usual step budget (chat requests send none: the server's own limit applies).
    func step(system: String, turns: [AgentTurn], maxTokens: Int? = nil, allowWebSearch: Bool = true) -> AsyncThrowingStream<StepEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let search = searchesThisStep(allowed: allowWebSearch)
                do {
                    do {
                        try await stream(system: system, turns: turns, webSearch: search, maxTokens: maxTokens, into: continuation)
                    } catch RejectedHint.lowEffort {
                        // This is a pre-stream HTTP rejection. The retry cannot
                        // replay a proposed action and is never retried itself.
                        Self.effortTurnedDown(choice)
                        try Task.checkCancellation()
                        try await stream(system: system, turns: turns, webSearch: search, maxTokens: maxTokens, into: continuation)
                    } catch ModelError.provider(let status, let message) where search && status == 400 && message.lowercased().contains("web") {
                        // This account cannot use web search: go on without it. The refusal comes
                        // as the request's status, before any of the reply, so nothing is repeated.
                        Self.webSearchRefused = true
                        try await stream(system: system, turns: turns, webSearch: false, maxTokens: maxTokens, into: continuation)
                    } catch ModelError.provider(let status, let message)
                                where status == 400 && Self.asksOneCall(choice) && message.contains("parallel_tool_calls") {
                        // The provider doesn't take the one-call setting: go on without it, for
                        // the rest of the run. Like the search refusal, it comes before any reply.
                        Self.oneCallRefused = true
                        try await stream(system: system, turns: turns, webSearch: search, maxTokens: maxTokens, into: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Opens the connection a task's steps will use, without asking the model anything (a cloud
    /// request would cost money).
    func warmConnection() async {
        guard let request = try? Self.request(provider: choice.provider, baseURL: choice.baseURL, key: key, path: "/models", timeout: 5) else { return }
        _ = try? await Self.send(request)
    }

    private func stream(system: String, turns: [AgentTurn], webSearch: Bool, maxTokens: Int?,
                        into continuation: AsyncThrowingStream<StepEvent, Error>.Continuation) async throws {
        try await choice.verifyLocalDestination()
        let anthropic = choice.provider == .anthropic, openai = choice.provider == .openai
        let request = try stepRequest(system: system, turns: turns, webSearch: webSearch, maxTokens: maxTokens)
        let (bytes, response) = try await openStream(request)
        let http = response as? HTTPURLResponse
        let isStream = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("event-stream") ?? false
        if let http, !(200..<300).contains(http.statusCode) || !isStream {
            // An error, or a server that answered all at once although a stream was asked for.
            let checkHint = http.statusCode == 400 && !anthropic
            var body = Data()
            for try await byte in bytes {
                if body.isEmpty && !checkHint { continuation.yield(.firstByte) }
                body.append(byte)
                if http.statusCode >= 300, body.count > 16_384 { break }
            }
            do {
                try Self.check(response, body)
            } catch ModelError.provider(let status, let message) where checkHint && Self.rejectsEffort(message) {
                // Use the actual transmitted flag. A concurrent inventory refresh
                // may already have changed which models are eligible.
                if Self.sentLowEffort(request.httpBody) { throw RejectedHint.lowEffort }
                throw ModelError.provider(status: status, message: message)
            }
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw ModelError.unreadable }
            let reply = anthropic ? try Self.anthropicReply(object) : openai ? try WireReply.responsesReply(object) : try Self.chatReply(object)
            if !reply.text.isEmpty { continuation.yield(.text(reply.text)) }
            for call in reply.calls {
                continuation.yield(.callOpened(name: call.name))
                continuation.yield(.callArguments(name: call.name, json: String(decoding: call.arguments, as: UTF8.self)))
                continuation.yield(.callClosed(call))
            }
            continuation.yield(.finished(reply))
            return
        }

        var anthropicReader = AnthropicStreamReader()
        var responsesReader = ResponsesStreamReader()
        var chatReader = ChatStreamReader()
        var started = false
        var sawDone = false
        for try await line in bytes.lines {
            if !started {
                started = true
                continuation.yield(.firstByte)
            }
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                sawDone = true
                break
            }
            // Dropping a damaged event can splice two *valid* fragments into the wrong
            // email address, text, or coordinate. Never execute a repaired stream.
            if payload.isEmpty { continue }
            guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { throw StepProblem.cutOff }
            let events = anthropic ? try anthropicReader.take(event) : openai ? try responsesReader.take(event) : try chatReader.take(event)
            events.forEach { continuation.yield($0) }
            // A chat server may keep the connection open after finish_reason.
            // Its final delta has already been processed, including any tool calls.
            if anthropicReader.stopped || responsesReader.stopped || chatReader.ended { break }
        }
        // A stream that ended without the provider's own end is a reply cut off part way: a call
        // still being written would otherwise be taken as whole (chat), or sent back with no
        // result for it, which the next request is refused for (Anthropic).
        if anthropic {
            guard anthropicReader.stopped else { throw StepProblem.cutOff }
            continuation.yield(.finished(try anthropicReader.reply()))
        } else if openai {
            continuation.yield(.finished(try responsesReader.reply()))
        } else {
            guard sawDone || chatReader.ended else { throw StepProblem.cutOff }
            chatReader.end().forEach { continuation.yield($0) }
            continuation.yield(.finished(chatReader.reply()))
        }
    }

    /// Fast receives one candidate and its owner words. Reject a planner transcript,
    /// tool results or a picture before constructing messages for either wire format.
    private func proposalBody(system: String, turns: [AgentTurn], allowed: Set<String>) throws -> [String: Any] {
        guard turns.count == 1, case let .results(results, nil, note, words) = turns.first,
              results.isEmpty, !allowed.isEmpty else { throw ModelError.unreadable }
        if choice.provider.needsKey {
            guard choice.isConfigured, key?.isEmpty == false,
                  allowed == ["click", "done"] || allowed == ["open_app", "done"] ||
                  allowed == [LocalDriver.Check.tool] else { throw ModelError.unreadable }
        }
        let tools = briefReview && allowed == ["update_task"] ? [PlannerReview.plannerSchema] : LocalDriver.tools(allowed)
        guard tools.count == allowed.count else { throw ModelError.unreadable }
        let user = ["role": "user", "content": note + "\nOwner request: " + words.joined(separator: " ")]
        let budget = choice.provider.onDevice ? 128 : 512
        var body: [String: Any] = ["model": choice.model, "stream": true]
        if choice.provider == .anthropic {
            // This is a first user turn, even on models that accept mid-task
            // system messages. Do not send planner search or fallback options.
            body["system"] = system
            body["messages"] = [user]
            body["tools"] = try tools.map { tool -> [String: Any] in
                guard let function = tool["function"] as? [String: Any],
                      let name = function["name"], let description = function["description"],
                      let schema = function["parameters"] else { throw ModelError.unreadable }
                return ["name": name, "description": description, "input_schema": schema]
            }
            body["max_tokens"] = budget
            if Self.takesEffort(choice.model) { body["output_config"] = ["effort": "low"] }
        } else if choice.provider == .openai {
            body = responsesBody(system: system, input: [user], tools: try tools.map { tool in
                guard let function = tool["function"] as? [String: Any],
                      let name = function["name"], let description = function["description"],
                      let schema = function["parameters"] else { throw ModelError.unreadable }
                return Self.responsesTool(name: name, description: description, schema: schema)
            })
            body["max_output_tokens"] = budget
        } else {
            body["messages"] = [["role": "system", "content": system], user]
            body["tools"] = tools
            body["tool_choice"] = "auto"
            if choice.provider.onDevice {
                body["max_tokens"] = budget
                body["temperature"] = 0
                if briefReview, allowed == ["update_task"], LMStudio.StepEffort.loaded(choice)?.offersOff == true {
                    body["reasoning_effort"] = "none"
                } else if LMStudio.StepEffort.requestsLow(choice) {
                    body["reasoning_effort"] = "low"
                }
            } else {
                body["max_completion_tokens"] = budget
            }
        }
        return body
    }

    func stepRequest(system: String, turns: [AgentTurn], webSearch: Bool, maxTokens: Int?) throws -> URLRequest {
        let anthropic = choice.provider == .anthropic
        let path = anthropic ? "/messages" : choice.provider == .openai ? "/responses" : "/chat/completions"
        var request = try Self.request(provider: choice.provider, baseURL: choice.baseURL, key: key, path: path, timeout: choice.provider.onDevice ? 600 : 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        var body: [String: Any] = ["model": choice.model, "stream": true]
        if let allowedTools {
            body = try proposalBody(system: system, turns: turns, allowed: allowedTools)
        } else if anthropic {
            // The instructions and tools are the same on every step: marked for Anthropic's
            // prompt cache, so each step after the first reads them from the cache.
            let cache = ["type": "ephemeral"]
            body["system"] = [["type": "text", "text": system, "cache_control": cache] as [String: Any]]
            body["messages"] = try Self.anthropicMessages(turns, model: choice.model)
            var tools: [[String: Any]] = []
            // Anthropic runs the search itself and puts the results in the reply. It goes first,
            // so the last tool, which carries the cache mark, is always the same one.
            if webSearch { tools.append(["type": "web_search_20260318", "name": "web_search", "max_uses": 5]) }
            tools += AgentTools.all.map { ["name": $0.name, "description": $0.description, "input_schema": $0.schema] }
            tools[tools.count - 1]["cache_control"] = cache
            body["tools"] = tools
            body["max_tokens"] = maxTokens ?? Self.anthropicStepTokens
            // The conversation only ever grows, so each step reads everything before it from the
            // cache: automatic caching moves the mark to the newest block on every request.
            body["cache_control"] = cache
            var betas: [String] = []
            if Self.anthropicFallbackModels.contains(choice.model) {
                body["fallbacks"] = "default"
                betas.append(Self.anthropicFallbackBeta)
            }
            if Self.checksThinking(choice.model) {
                body["thinking"] = ["type": "adaptive", "block_binding": ["prefix_mismatch_behavior": "drop_block"]] as [String: Any]
                betas.append(Self.thinkingBindingBeta)
            }
            if !betas.isEmpty { request.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta") }
            // Each step is one small action: low effort answers fastest.
            if Self.takesEffort(choice.model) { body["output_config"] = ["effort": "low"] }
        } else if choice.provider == .openai {
            body = responsesBody(system: system, input: try Self.responsesInput(turns),
                                 tools: AgentTools.all.map { Self.responsesTool(name: $0.name, description: $0.description, schema: $0.schema) })
        } else {
            body["messages"] = [["role": "system", "content": system] as [String: Any]]
                + Self.chatMessages(turns, textOnly: choice.provider.onDevice && ModelVision.isBlind(choice))
            body["tools"] = AgentTools.all.map {
                ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema]] as [String: Any]
            }
            body["tool_choice"] = "auto"
            // Prefer repeatable tool arguments for Mac actions. Conversation
            // replies continue to use the server's own sampling settings.
            if LMStudio.serves(choice) { body["temperature"] = 0 }
            if LMStudio.StepEffort.requestsLow(choice) {
                body["reasoning_effort"] = "low"
            }
        }
        if bufferedStep && choice.provider.onDevice && allowedTools == nil { body["stream"] = false }
        if choice.provider == .gemini || choice.provider == .meta, Self.asksLowEffort(choice) { body["reasoning_effort"] = "low" }
        if Self.asksOneCall(choice) { body["parallel_tool_calls"] = false }
        // A fixed key order: the same instructions and tools are byte for byte the same each time,
        // so a server can reuse what it already read.
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// A one-word request with the same instructions and tools a task starts with, so a local
    /// server has read them before the first real request.
    func warm(system: String) async throws {
        guard allowedTools == nil, choice.provider.onDevice else { return }
        try await choice.verifyLocalDestination()
        var request = try Self.request(provider: choice.provider, baseURL: choice.baseURL, key: nil, path: "/chat/completions", timeout: 180)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        var body: [String: Any] = [
            "model": choice.model, "stream": false, "max_tokens": 1,
            "messages": [["role": "system", "content": system], ["role": "user", "content": "Ready?"]],
            "tools": AgentTools.all.map {
                ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema]] as [String: Any]
            },
            "tool_choice": "auto",
        ]
        if LMStudio.StepEffort.requestsLow(choice) { body["reasoning_effort"] = "low" }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        _ = try? await Self.send(request)
    }

    /// Claude models that accept an effort setting.
    private static func takesEffort(_ model: String) -> Bool {
        ["claude-fable-5", "claude-mythos-5", "claude-opus-5", "claude-sonnet-5", "claude-haiku-5", "claude-opus-4-8", "claude-opus-4-7"]
            .contains { model.hasPrefix($0) }
    }

    /// Whether words the owner adds mid-task go to this Claude model as a system message after
    /// the tool results (Opus 5.5, Fable 5.2), or as a text block after the last tool result
    /// (Sonnet 5.5, Haiku 5.5, and any model not known to take the system message), as
    /// Anthropic's "Mid-conversation system messages" page says (checked 2026-12-17).
    static func ownerWordsAsSystemMessage(_ model: String) -> Bool {
        model.hasPrefix("claude-opus-5-5") || model.hasPrefix("claude-fable-5-2")
    }

    /// Count raw image bytes before base64 expansion, including reused pictures.
    static func pictureBytes(_ turns: [AgentTurn], for choice: ModelChoice) -> Int {
        if choice.provider.onDevice && ModelVision.isBlind(choice) { return 0 }
        var bytes = 0
        for turn in turns.reversed() {
            switch turn {
            case .request(_, let data): bytes += data.count
            case .results(let results, let data, _, _):
                bytes += (data?.count ?? 0) + results.reduce(0) { $0 + ($1.image?.count ?? 0) }
            case .reply: continue
            }
            if !choice.provider.keepsPictures && turn.hasImage { break }
        }
        return bytes
    }

    // MARK: - Anthropic

    /// The transcript in Anthropic's format, append-only: every message goes out exactly as it
    /// went the first time, pictures and thinking included. Changing a message Claude has already
    /// read invalidates the thinking it wrote after it ("preserved thinking": Opus 5.5 and later
    /// may refuse the request) and misses the cache from that point, so nothing is ever trimmed;
    /// the cache makes the older pictures cheap and quick to re-read.
    static func anthropicMessages(_ turns: [AgentTurn], model: String) throws -> [[String: Any]] {
        let wordsAsSystem = ownerWordsAsSystemMessage(model)
        var messages: [[String: Any]] = []
        for turn in turns {
            switch turn {
            case .request(let text, let image):
                messages.append(["role": "user", "content": [anthropicImage(image), ["type": "text", "text": text]]])
            case .reply(let text, let calls, let raw):
                var content: [[String: Any]]
                if let raw, let blocks = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]] {
                    content = blocks
                } else {
                    content = text.isEmpty ? [] : [["type": "text", "text": text]]
                    for call in calls {
                        let input = (try? JSONSerialization.jsonObject(with: call.arguments)) ?? [String: Any]()
                        content.append(["type": "tool_use", "id": call.id, "name": call.name, "input": input])
                    }
                }
                // A reply that was only thinking still needs something in it.
                if content.isEmpty { content = [["type": "text", "text": "\u{2026}"]] }
                messages.append(["role": "assistant", "content": content])
            case .results(let results, let image, let screenNote, let ownerWords):
                var content: [[String: Any]] = results.map {
                    ["type": "tool_result", "tool_use_id": $0.id,
                     "content": [["type": "text", "text": $0.text]] + ($0.image.map { [anthropicImage($0)] } ?? [])]
                }
                let words = ownerWords.joined(separator: " ")
                if !words.isEmpty, !wordsAsSystem {
                    content.append(["type": "text", "text": "The owner said this while you were working: \(words)"])
                }
                if image != nil || !screenNote.isEmpty {
                    content.append(["type": "text", "text": screenNote.isEmpty ? "The screen now:" : "The screen now:\n\(screenNote)"])
                }
                if let image { content.append(anthropicImage(image)) }
                messages.append(["role": "user", "content": content])
                if !words.isEmpty, wordsAsSystem {
                    messages.append(["role": "system", "content": "The user sent the following message while you were working: \(words)"])
                }
            }
        }
        return messages
    }

    private static func anthropicImage(_ jpeg: Data) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]]
    }

    static func anthropicReply(_ object: [String: Any]) throws -> AgentReply {
        if object["stop_reason"] as? String == "refusal" {
            let details = object["stop_details"] as? [String: Any]
            throw ModelError.declined(details?["explanation"] as? String ?? "")
        }
        guard let content = object["content"] as? [[String: Any]] else { throw ModelError.unreadable }
        return try WireReply.anthropicReply(content: content, paused: object["stop_reason"] as? String == "pause_turn",
                                  truncated: object["stop_reason"] as? String == "max_tokens")
    }

    // MARK: - Chat completions (Gemini, Muse, LM Studio, Ollama)

    /// Only the newest screenshot is sent as a picture: local models have small context windows,
    /// and these formats have no earlier thinking to keep intact.
    static func chatMessages(_ turns: [AgentTurn], textOnly: Bool) -> [[String: Any]] {
        // Only the newest picture: earlier messages then stay the same from step to step, so a local
        // server can reuse its work on them, and the context stays small.
        // A model that cannot see pictures gets none: it works from the controls list in the text.
        let latestPicture = turns.lastIndex(where: \.hasImage)
        var messages: [[String: Any]] = []
        for (index, turn) in turns.enumerated() {
            switch turn {
            case .request(let text, let image):
                let omitted = !textOnly && index != latestPicture
                let words = omitted ? text + "\n(The screenshot that came with this is no longer shown.)" : text
                var parts: [[String: Any]] = [["type": "text", "text": words]]
                if !textOnly && index == latestPicture { parts.append(Self.chatImage(image)) }
                messages.append(["role": "user", "content": parts])
            case .reply(let text, let calls, _):
                var message: [String: Any] = ["role": "assistant", "content": text]
                if !calls.isEmpty {
                    message["tool_calls"] = calls.map { call in
                        var sent: [String: Any] = ["id": call.id, "type": "function",
                            "function": ["name": call.name, "arguments": String(decoding: call.arguments, as: UTF8.self)]]
                        if let extra = call.extra { sent["extra_content"] = try? JSONSerialization.jsonObject(with: extra) }
                        return sent
                    }
                }
                messages.append(message)
            case .results(let results, let image, let screenNote, let ownerWords):
                for result in results {
                    messages.append(["role": "tool", "tool_call_id": result.id, "content": result.text])
                }
                // The owner's words and the screen go in one message after the tool messages.
                var parts: [[String: Any]] = []
                let words = ownerWords.joined(separator: " ")
                if !words.isEmpty {
                    parts.append(["type": "text", "text": "The owner said this while you were working: \(words)"])
                }
                // A tool message carries only text, so a close-up comes right after it, once.
                if !textOnly, index == turns.count - 1 {
                    for closeUp in results.compactMap(\.image) {
                        parts += [["type": "text", "text": "The close-up you asked for:"], Self.chatImage(closeUp)]
                    }
                }
                // On a changed screen the runner supplies both an image and controls. A
                // text-only model still needs the controls, just as on an unchanged screen.
                if let image, !textOnly {
                    if index == latestPicture {
                        parts.append(["type": "text", "text": screenNote.isEmpty ? "The screen now:" : "The screen now:\n\(screenNote)"])
                        parts.append(Self.chatImage(image))
                    } else {
                        parts.append(["type": "text", "text": "(An earlier screenshot, no longer shown.)"])
                    }
                } else if !screenNote.isEmpty {
                    parts.append(["type": "text", "text": "The screen now:\n\(screenNote)"])
                }
                if !parts.isEmpty { messages.append(["role": "user", "content": parts]) }
            }
        }
        return messages
    }

    private static func chatImage(_ jpeg: Data) -> [String: Any] {
        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]]
    }

    static func chatReply(_ object: [String: Any]) throws -> AgentReply {
        guard let choices = object["choices"] as? [[String: Any]], let message = choices.first?["message"] as? [String: Any]
        else { throw ModelError.unreadable }
        let finishReason = choices.first?["finish_reason"] as? String
        try WireReply.checkChatRefusal(message, finishReason: finishReason)
        let text = message["content"] as? String ?? ""
        var calls: [ToolCall] = []
        let raw = (message["tool_calls"] as? [[String: Any]]) ?? []
        let truncated = finishReason == "length"
        var ids: Set<String> = []
        for (index, call) in raw.enumerated() {
            let id = (call["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "call_\(index)"
            guard !truncated, let function = call["function"] as? [String: Any],
                  let name = function["name"] as? String, !name.isEmpty,
                  let arguments = WireReply.chatArguments(function["arguments"]), ids.insert(id).inserted else { continue }
            calls.append(ToolCall(id: id, name: name, arguments: arguments, extra: WireReply.extra(call)))
        }
        return AgentReply(text: text, calls: calls, providerContent: nil,
                          truncated: truncated, droppedCalls: raw.count - calls.count)
    }
}
