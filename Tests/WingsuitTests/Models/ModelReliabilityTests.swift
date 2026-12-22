import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ModelChecks {
    @Test func visionFollowsServerAndModel() throws {
        let name = "Wingsuit.VisionFixture.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(name))
        defer { FixtureDefaults.remove(defaults, suite: name) }
        let first = ModelChoice(provider: .local, baseURL: LocalServer.ollamaURL, model: "same", source: "Ollama")
        let second = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "same", source: "LM Studio")
        ModelVision.record([("same", false), ("other", false)], baseURL: first.baseURL, defaults: defaults)
        ModelVision.record([("same", true)], baseURL: second.baseURL, defaults: defaults)
        #expect(ModelVision.isBlind(first, defaults: defaults))
        #expect(!ModelVision.isBlind(second, defaults: defaults))
        ModelVision.record([("same", true)], baseURL: first.baseURL, defaults: defaults)
        #expect(!ModelVision.isBlind(first, defaults: defaults))
        var other = first
        other.model = "other"
        #expect(ModelVision.isBlind(other, defaults: defaults))
    }

    @Test func ollamaRemoteModelsStayOutOfLocalRoutes() throws {
        for id in ["foo:cloud", "org/foo:120b-cloud", "foo-cloud:latest", "foo:Cloud-8b", "foo-cloud"] {
            let choice = ModelChoice(provider: .local, baseURL: LocalServer.ollamaURL, model: id, source: "Ollama")
            #expect(!choice.isConfigured)
        }
        #expect(!LocalServer.cloudTag("cloud/local:8b"))
        #expect(!LocalServer.cloudTag("foo:8b"))
        for field in ["remote_host", "remote_model"] {
            let object: [String: Any] = [field: "remote", "capabilities": ["vision", "tools"]]
            let data = try JSONSerialization.data(withJSONObject: object)
            #expect(LocalServer.Details(data)?.remote == true)
        }
        let local = LocalServer.Details(Data(#"{"capabilities":["tools"]}"#.utf8))
        #expect(local?.remote == false)
        #expect(local?.capabilities == ["tools"])
        #expect(LocalServer.Details(Data("{}".utf8)) == nil)
        #expect(LocalServer.Details(Data(#"{"error":"not found"}"#.utf8)) == nil)
    }

    @Test func chatRejectsIncompleteEmptyAndMalformedStreams() throws {
        var parser = ReplyParser(anthropic: false)
        let first = try parser.take(#"data: {"choices":[{"delta":{"content":"draft"}}]}"#)
        #expect(first == ["draft"])
        #expect(throws: StepProblem.self) { try parser.checkComplete() }
        #expect(throws: ModelError.self) { _ = try parser.take("data: {bad") }
        #expect(throws: StepProblem.self) {
            _ = try parser.take(#"data: {"choices":[{"finish_reason":"length","delta":{}}]}"#)
        }
        var empty = ReplyParser(anthropic: false)
        _ = try empty.take("data: [DONE]")
        #expect(throws: ModelError.self) { try empty.checkComplete() }
        var claude = ReplyParser(anthropic: true)
        #expect(throws: StepProblem.self) {
            _ = try claude.take(#"data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#)
        }
    }

    @Test func chatAcceptsCompleteFinalTextAndSingleDocuments() throws {
        var parser = ReplyParser(anthropic: false)
        let last = try parser.take(#"data: {"choices":[{"delta":{"content":"final"},"finish_reason":"stop"}]}"#)
        #expect(last == ["final"])
        try parser.checkComplete()
        let doc = Data(#"{"choices":[{"message":{"content":"complete"},"finish_reason":"stop"}]}"#.utf8)
        let text = try parser.document(doc)
        #expect(text == "complete")
        let partial = Data(#"{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}]}"#.utf8)
        #expect(throws: StepProblem.self) { _ = try parser.document(partial) }
        var claude = ReplyParser(anthropic: true)
        _ = try claude.take(#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"done"}}"#)
        _ = try claude.take(#"data: {"type":"message_stop"}"#)
        try claude.checkComplete()
    }

    @Test func conversationCommitsOnlyWholeExchanges() async {
        var received: [[String]] = []
        let conversation = Conversation { _, _, messages in
            received.append(messages.map(\.text))
            let cutOff = messages.last?.text == "interrupted"
            return AsyncThrowingStream { stream in
                stream.yield(cutOff ? "incomplete" : "complete")
                if cutOff { stream.finish(throwing: StepProblem.cutOff) } else { stream.finish() }
            }
        }
        conversation.attach(ModelChoice(provider: .local, baseURL: "", model: "fixture", source: "fixture"))
        func ask(_ words: String) async -> String? {
            await withCheckedContinuation { end in
                conversation.ask(words, screenshot: nil, onText: { _ in }, onEnd: { end.resume(returning: $0) })
            }
        }
        let first = await ask("first")
        #expect(first == nil)
        let problem = await ask("interrupted")
        #expect(problem != nil)
        conversation.ask("cancelled", screenshot: nil, onText: { _ in
            Issue.record("An immediately cancelled turn emitted text")
        }, onEnd: { _ in Issue.record("A cancelled callback reached the next turn") })
        conversation.stop()
        let last = await ask("last")
        #expect(last == nil)
        #expect(received.count == 3)
        #expect(received.last == ["first", "complete", "last"])
    }
}
