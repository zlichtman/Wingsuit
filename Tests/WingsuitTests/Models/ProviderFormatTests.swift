import Foundation
import Synchronization
import Testing
import WingsuitKernel
@testable import Wingsuit

/// Answers a request with a status and body given in its own headers. No server or key.
private final class CannedReply: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let refused = request.value(forHTTPHeaderField: "Refuse")
        let type = refused == nil ? "text/event-stream" : "application/json"
        let body = refused.map { #"{"error":{"message":"\#($0)"}}"# } ?? request.value(forHTTPHeaderField: "Events") ?? ""
        let response = HTTPURLResponse(url: request.url!, statusCode: refused == nil ? 200 : 400, httpVersion: nil,
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.replacingOccurrences(of: "|", with: "\n\n").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// The formats of the cloud providers beyond Claude's, from the shapes in their own documentation.
extension AllChecks.ModelChecks {
    private var openAI: ModelChoice {
        ModelChoice(provider: .openai, baseURL: ProviderKind.openai.baseURL, model: UUID().uuidString, source: "OpenAI")
    }

    private func object(_ json: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    nonisolated private static let reasoning = #"{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"sealed"}"#
    nonisolated private static let click = #"{"type":"function_call","id":"fc_1","call_id":"call_1","name":"click","status":"completed","arguments":"{\"x\":5,\"y\":6}"}"#

    @Test func anOpenAIReplyRunsWhenWholeAndGoesBackUnchanged() throws {
        var reader = ResponsesStreamReader()
        var closed: [ToolCall] = []
        for json in [#"{"type":"response.created","response":{}}"#,
                     #"{"type":"response.output_item.done","output_index":0,"item":\#(Self.reasoning)}"#,
                     #"{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","call_id":"call_1","name":"click","arguments":""}}"#,
                     #"{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"x\":5"}"#] {
            for case .callClosed(let call) in try reader.take(object(json)) { closed.append(call) }
        }
        #expect(closed.isEmpty && !reader.stopped)
        #expect(throws: StepProblem.self) { try reader.reply() }
        for json in [#"{"type":"response.output_item.done","output_index":1,"item":\#(Self.click)}"#,
                     #"{"type":"response.completed","response":{"status":"completed","output":[]}}"#] {
            for case .callClosed(let call) in try reader.take(object(json)) { closed.append(call) }
        }
        let reply = try reader.reply()
        #expect(closed.map(\.name) == ["click"] && reply.calls == closed && reader.stopped)

        let turns: [AgentTurn] = [.request(text: "go", image: Data("one".utf8)),
            .reply(text: reply.text, calls: reply.calls, providerContent: reply.providerContent),
            .results([ToolResult(id: "call_1", name: "click", text: "Clicked.")], image: Data("two".utf8), ownerWords: ["the blue one"])]
        let input = try ModelClient.responsesInput(turns)
        #expect(input.map { $0["type"] as? String ?? $0["role"] as? String } ==
                ["user", "reasoning", "function_call", "function_call_output", "user"])
        #expect(input[1]["encrypted_content"] as? String == "sealed")
        func wire(_ items: [[String: Any]]) throws -> [Data] { try items.map { try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys) } }
        // Only ever grows, so the provider's cache and the reasoning before a point stay valid.
        #expect(try wire(ModelClient.responsesInput(Array(turns.prefix(1)))) == Array(wire(input).prefix(1)))
    }

    @Test func aCutOffOpenAICallIsNeverRunOrSentBack() throws {
        let cut = Self.click.replacingOccurrences(of: "completed", with: "incomplete")
        var reader = ResponsesStreamReader()
        let events = try reader.take(object(#"{"type":"response.output_item.done","output_index":0,"item":\#(cut)}"#))
        _ = try reader.take(object(#"{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"#))
        let reply = try reader.reply()
        #expect(events.isEmpty && reply.calls.isEmpty && reply.truncated && reply.droppedCalls == 1 && reply.providerContent == nil)
        let refusal = try object(#"{"status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"No."}]}]}"#)
        #expect(throws: ModelError.declined("No.")) { try WireReply.responsesReply(refusal) }
        // A task that outgrew the model starts over from its record, even when told mid-stream.
        let full = try object(#"{"status":"failed","error":{"code":"context_length_exceeded","message":"Too long."}}"#)
        #expect { try WireReply.responsesReply(full) } throws: { ($0 as? ModelError)?.contextFull == true }
    }

    @Test func aModelWithoutEffortIsAskedAgainWithoutItAndRemembered() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CannedReply.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let sent = Mutex<[Bool]>([])
        let choice = openAI
        var client = ModelClient(choice: choice, key: "fixture")
        client.openStream = { request in
            #expect(request.url?.path == "/v1/responses")
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any]
            let low = body?["reasoning"] != nil
            sent.withLock { $0.append(low) }
            #expect(body?["store"] as? Bool == false)
            var reply = URLRequest(url: URL(string: "wingsuit-fixture://step")!)
            if low { reply.setValue("Unsupported parameter: 'reasoning.effort' is not supported with this model.", forHTTPHeaderField: "Refuse") }
            else { reply.setValue(#"data: {"type":"response.completed","response":{"status":"completed","output":[\#(Self.click)]}}|"#, forHTTPHeaderField: "Events") }
            return try await session.bytes(for: reply)
        }
        for _ in 0..<2 {
            var calls: [ToolCall] = []
            for try await case .finished(let reply) in client.step(system: "", turns: []) { calls = reply.calls }
            #expect(calls.map(\.name) == ["click"])
        }
        #expect(sent.withLock { $0 } == [true, false, false])
    }

    @Test func geminiSignaturesGoBackWithTheirCall() throws {
        var reader = ChatStreamReader()
        let chunk = #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"wait","arguments":"{}"},"extra_content":{"google":{"thought_signature":"sig"}}}]},"finish_reason":"tool_calls"}]}"#
        _ = try reader.take(object(chunk))
        let messages = ModelClient.chatMessages([.reply(text: "", calls: reader.reply().calls, providerContent: nil)], textOnly: false)
        let call = try #require((messages.first?["tool_calls"] as? [[String: Any]])?.first)
        #expect((call["extra_content"] as? [String: [String: String]])?["google"]?["thought_signature"] == "sig")
    }

    @Test func aCloseUpReachesEveryFormatOnce() throws {
        let picture = Data("close".utf8)
        let encoded = picture.base64EncodedString()
        let call = ToolCall(id: "c", name: "look_closer", arguments: Data("{}".utf8))
        let turns: [AgentTurn] = [.request(text: "go", image: Data("p".utf8)), .reply(text: "", calls: [call], providerContent: nil),
                                  .results([ToolResult(id: "c", name: "look_closer", text: "Close-up", image: picture)], image: nil, screenNote: "Same")]
        for messages in [try ModelClient.anthropicMessages(turns, model: "claude-opus-5-5"), ModelClient.chatMessages(turns, textOnly: false),
                         try ModelClient.responsesInput(turns)] {
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: messages, options: .withoutEscapingSlashes), as: UTF8.self)
            #expect(wire.components(separatedBy: encoded).count == 2)
        }
        let blind = try JSONSerialization.data(withJSONObject: ModelClient.chatMessages(turns, textOnly: true), options: .withoutEscapingSlashes)
        #expect(!String(decoding: blind, as: UTF8.self).contains(encoded))
    }
}
