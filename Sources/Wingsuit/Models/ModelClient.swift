import Foundation
import WingsuitKernel

struct ChatMessage: Equatable, Sendable {
    enum Role: String, Sendable { case user, assistant }
    var role: Role
    var text: String
    /// A JPEG of the screen that goes with this message, if Wingsuit was allowed to look.
    var image: Data? = nil
}

/// Talks to one attached model. Three wire formats cover everything supported so far: Anthropic's
/// Messages, OpenAI's Responses for steps with tools, and the chat-completions format used by
/// Google Gemini, Meta Muse, LM Studio, Ollama and OpenAI's plain answers.
struct ModelClient: Sendable {
    var choice: ModelChoice
    var key: String?
    /// Whether a task's steps offer the provider's own web search, decided once when the task
    /// begins, with its instructions; nil decides from the setting at each step.
    var webSearch: Bool?
    /// A restricted, text-only proposal. The executor still checks every call.
    var allowedTools: Set<String>?
    /// One bounded routing decision. Never changes effort on general planning or execution.
    var briefReview = false
    /// One whole local reply after a broken stream, before any tool was dispatched.
    var bufferedStep = false
    var openStream: @Sendable (URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) = ModelClient.open

    /// Anthropic's API version and the beta that lets a declined request fall back to another
    /// Claude model inside the same call. Both as documented on platform.claude.com.
    static let anthropicVersion = "2026-10-21"
    static let anthropicFallbackBeta = "server-side-fallback-2026-07-01"
    /// The models whose declines the API can retry on a fallback model.
    static let anthropicFallbackModels: Set<String> = [
        "claude-fable-5-2", "claude-fable-5-1", "claude-fable-5",
        "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5",
    ]

    // MARK: - Which models exist

    /// Meta's catalog also lists media generators and transcription models. Offer
    /// only standard versions of the vision and tool families, excluding Contributor mode.
    static func supportsMuseModel(_ id: String) -> Bool {
        id.wholeMatch(of: #/muse-(?:wonder|spark|ember)-[0-9]+\.[0-9]+/#) != nil
    }

    /// The Muse model offered first: Spark, not the newest model, which may be a Wonder preview
    /// at several times Spark's price.
    static let museDefault = "muse-spark-1.3"

    /// Muse models in the order offered: `museDefault`, then Spark, Ember and Wonder, each newest
    /// version first.
    static func orderMuse(_ ids: [String]) -> [String] {
        func rank(_ id: String) -> (Int, [Int]) {
            let family = ["spark", "ember", "wonder"].firstIndex { id.hasPrefix("muse-\($0)-") } ?? 3
            let version = id.split(separator: "-").last?.split(separator: ".").compactMap { Int($0) } ?? []
            return (id == museDefault ? -1 : family, version)
        }
        return ids.sorted { first, second in
            let (a, b) = (rank(first), rank(second))
            if a.0 != b.0 { return a.0 < b.0 }
            if a.1 != b.1 { return b.1.lexicographicallyPrecedes(a.1) }
            return first < second
        }
    }

    /// The models this account or server offers, the best default first.
    static func listModels(provider: ProviderKind, baseURL: String, key: String?, timeout: TimeInterval = 15) async throws -> [String] {
        let request = try Self.request(provider: provider, baseURL: baseURL, key: key, path: "/models", timeout: timeout)
        let (data, response) = try await send(request)
        try check(response, data)

        struct Listing: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { throw ModelError.unreadable }
        var ids = listing.data.map(\.id)
        if provider == .meta { return orderMuse(ids.filter(supportsMuseModel)) }
        if provider != .anthropic {
            // These lists also carry models that cannot hold a conversation.
            let notChat = ["embedding", "tts", "whisper", "audio", "image", "dall-e", "moderation",
                           "realtime", "transcribe", "imagen", "veo", "aqa", "sora", "search"]
            ids = ids.filter { id in !notChat.contains { id.lowercased().contains($0) } }
        }
        if provider == .anthropic, let preferred = ids.firstIndex(of: "claude-opus-5-5") {
            ids.insert(ids.remove(at: preferred), at: 0)
        }
        return ids
    }

    // MARK: - Asking

    /// Sends the conversation and yields the reply as it is written.
    func reply(system: String, messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            guard !Task.isCancelled else {
                continuation.finish(throwing: CancellationError())
                return
            }
            let task = Task {
                do {
                    try await choice.verifyLocalDestination()
                    // A restored choice may have just reported its capabilities. Rebuild
                    // the prompt without claims of sight before sending any text.
                    if ModelVision.isBlind(choice), messages.contains(where: { $0.image != nil }) {
                        throw LocalModelProblem.textOnly
                    }
                    let request = try makeRequest(system: system, messages: messages)
                    try Task.checkCancellation()
                    let (bytes, response) = try await openStream(request)
                    var parser = ReplyParser(anthropic: choice.provider == .anthropic)
                    if let http = response as? HTTPURLResponse,
                       !(200..<300).contains(http.statusCode) || http.mimeType == "application/json" {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                            if http.statusCode >= 300 && body.count > 16_384 { break }
                            guard body.count <= 4_194_304 else { throw ModelError.unreadable }
                        }
                        try Task.checkCancellation()
                        try Self.check(response, body)
                        continuation.yield(try parser.document(body))
                    } else {
                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            for piece in try parser.take(line) {
                                continuation.yield(piece)
                            }
                            if parser.finished { break }
                        }
                        try Task.checkCancellation()
                        try parser.checkComplete()
                    }
                    continuation.finish()
                } catch where Task.isCancelled || error is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch where error is ModelError || error is StepProblem || error is LocalModelProblem {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: ModelError.unreachable(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func makeRequest(system: String, messages: [ChatMessage]) throws -> URLRequest {
        guard allowedTools == nil else { throw ModelError.unreadable }
        let path = choice.provider == .anthropic ? "/messages" : "/chat/completions"
        var request = try Self.request(provider: choice.provider, baseURL: choice.baseURL, key: key, path: path, timeout: choice.provider.onDevice ? 600 : 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        var body: [String: Any] = ["model": choice.model, "stream": true]
        let anthropic = choice.provider == .anthropic
        let textOnly = ModelVision.isBlind(choice)
        let turns: [[String: Any]] = messages.map { message in
            guard let image = message.image, !textOnly else {
                return ["role": message.role.rawValue, "content": message.text]
            }
            let encoded = image.base64EncodedString()
            let parts: [[String: Any]] = anthropic
                ? [["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": encoded]],
                   ["type": "text", "text": message.text]]
                : [["type": "text", "text": message.text],
                   ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(encoded)"]]]
            return ["role": message.role.rawValue, "content": parts]
        }
        if choice.provider == .anthropic {
            body["system"] = system
            body["messages"] = turns
            // Room for the model's own thinking as well as a short answer.
            body["max_tokens"] = 4096
            if Self.anthropicFallbackModels.contains(choice.model) {
                body["fallbacks"] = "default"
                request.setValue(Self.anthropicFallbackBeta, forHTTPHeaderField: "anthropic-beta")
            }
        } else {
            body["messages"] = [["role": "system", "content": system] as [String: Any]] + turns
            // Muse defaults to high or maximum effort; a chat answer stays quick, as task steps do.
            if choice.provider == .meta { body["reasoning_effort"] = "low" }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: - Plumbing

    /// Validate the destination before adding credentials or the request body.
    static func request(provider: ProviderKind, baseURL: String, key: String?, path: String, timeout: TimeInterval) throws -> URLRequest {
        guard provider.accepts(baseURL: baseURL), let url = URL(string: baseURL + path) else {
            throw ModelError.unreadable
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        switch provider {
        case .anthropic:
            request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
            if let key { request.setValue(key, forHTTPHeaderField: "x-api-key") }
        case .openai, .gemini, .meta:
            if let key, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "authorization") }
        case .local:
            break
        }
        return request
    }

    /// Even a redirect that preserves the method would replay the screenshot and transcript.
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Discovery, chat, warm-up and steps share this policy and the warmed connection.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 600
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            throw ModelError.unreachable(error.localizedDescription)
        }
    }

    static func open(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        do {
            return try await session.bytes(for: request)
        } catch {
            throw ModelError.unreachable(error.localizedDescription)
        }
    }

    /// Turns an error status into the provider's own message.
    static func check(_ response: URLResponse, _ body: Data) throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        var message = ""
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let text = error["message"] as? String {
                message = text
            } else if let text = object["error"] as? String {
                message = text
            } else if let text = object["message"] as? String {
                message = text
            }
        } else if let items = try? JSONSerialization.jsonObject(with: body) as? [[String: Any]],
                  let error = items.first?["error"] as? [String: Any], let text = error["message"] as? String {
            message = text
        }
        throw ModelError.provider(status: http.statusCode, message: message)
    }
}

/// Reads a streamed reply one line at a time, in either wire format, and hands back the text
/// it carries. Kept apart from the network so it can be checked against recorded streams.
struct ReplyParser {
    let anthropic: Bool
    private(set) var finished = false
    private var hasText = false

    init(anthropic: Bool) {
        self.anthropic = anthropic
    }

    /// Some local servers return one JSON response even when a stream was requested.
    func document(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.unreadable
        }
        let reply = anthropic ? try ModelClient.anthropicReply(object) : try ModelClient.chatReply(object)
        if anthropic {
            try checkStop(object["stop_reason"] as? String)
        } else {
            let choices = object["choices"] as? [[String: Any]]
            try checkStop(choices?.first?["finish_reason"] as? String)
        }
        guard !reply.truncated, !reply.paused, reply.droppedCalls == 0, reply.calls.isEmpty,
              !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ModelError.unreadable }
        return reply.text
    }

    func checkComplete() throws {
        guard finished else { throw StepProblem.cutOff }
        guard hasText else { throw ModelError.unreadable }
    }

    private func checkStop(_ reason: String?) throws {
        guard let reason else { return }
        if anthropic ? !["end_turn", "stop_sequence"].contains(reason) : reason != "stop" {
            throw StepProblem.cutOff
        }
    }

    mutating func take(_ line: String) throws -> [String] {
        guard line.hasPrefix("data:") else { return [] }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard !payload.isEmpty else { return [] }
        if !anthropic && payload == "[DONE]" {
            finished = true
            return []
        }
        guard let data = payload.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw ModelError.unreadable }
        let pieces = anthropic ? try takeAnthropic(event) : try takeChatCompletion(event)
        if !hasText { hasText = pieces.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
        return pieces
    }

    private mutating func takeAnthropic(_ event: [String: Any]) throws -> [String] {
        switch event["type"] as? String {
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any] else { throw ModelError.unreadable }
            guard delta["type"] as? String == "text_delta" else { return [] }
            guard let text = delta["text"] as? String else { throw ModelError.unreadable }
            return [text]
        case "message_delta":
            // A decline is a normal reply with this stop reason, not an error status.
            guard let delta = event["delta"] as? [String: Any] else { throw ModelError.unreadable }
            let reason = delta["stop_reason"] as? String
            if reason == "refusal" {
                let details = (delta["stop_details"] as? [String: Any]) ?? (event["stop_details"] as? [String: Any])
                throw ModelError.declined(details?["explanation"] as? String ?? "")
            }
            try checkStop(reason)
            return []
        case "message_stop":
            finished = true
            return []
        case "error":
            let error = event["error"] as? [String: Any]
            throw ModelError.provider(status: 0, message: error?["message"] as? String ?? "The provider reported an error.")
        default:
            // Pings, thinking, fallback markers and anything added later.
            return []
        }
    }

    private mutating func takeChatCompletion(_ event: [String: Any]) throws -> [String] {
        if let error = event["error"] as? [String: Any] {
            throw ModelError.provider(status: 0, message: error["message"] as? String ?? "The provider reported an error.")
        }
        guard let choices = event["choices"] as? [[String: Any]] else { throw ModelError.unreadable }
        guard let first = choices.first else { return [] } // Usage-only event.
        if let reason = first["finish_reason"] as? String {
            try checkStop(reason)
            finished = true
        }
        guard let delta = first["delta"] as? [String: Any] else {
            if finished { return [] }
            throw ModelError.unreadable
        }
        guard let content = delta["content"], !(content is NSNull) else { return [] }
        guard let text = content as? String else { throw ModelError.unreadable }
        guard !text.isEmpty else { return [] }
        return [text]
    }
}
