import Foundation
import Synchronization
import Testing
import WingsuitKernel
@testable import Wingsuit

/// A session-local transport. No server, key or installed model is involved.
private final class EffortResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let error = request.value(forHTTPHeaderField: "Test-Rejection")
        let status = error == nil ? 200 : 400
        let body = error.map { #"{"error":{"message":"\#($0)"}}"# }
            ?? #"{"choices":[{"message":{"content":"Ready"},"finish_reason":"stop"}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension AllChecks.ModelChecks {
    private func effortInventory(_ choice: ModelChoice, default level: String = "high",
                                 options: [String] = ["low", "high"]) throws {
        let capabilities: [String: Any] = ["trained_for_tool_use": true,
            "reasoning": ["default": level, "allowed_options": options] as [String: Any]]
        let model: [String: Any] = ["key": choice.model, "type": "llm", "capabilities": capabilities]
        let data = try JSONSerialization.data(withJSONObject: ["models": [model]])
        let list = try #require(LMStudio.parse(data))
        LMStudio.StepEffort.record(list, baseURL: choice.baseURL)
    }

    @Test func desktopEffortRequiresAdvertisedSupportAtTheSameDestination() throws {
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:42013/v1",
                                 model: UUID().uuidString, source: "LM Studio")
        func body(_ target: ModelChoice, tools: Set<String>? = nil) throws -> [String: Any] {
            var client = ModelClient(choice: target, key: nil)
            client.allowedTools = tools
            let turns: [AgentTurn] = [.results([], image: nil, screenNote: "", ownerWords: ["Test"])]
            let request = try client.stepRequest(system: "", turns: turns, webSearch: false, maxTokens: nil)
            let data = try #require(request.httpBody)
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        #expect(try body(choice)["reasoning_effort"] == nil)
        try effortInventory(choice, default: "xhigh")
        #expect(try body(choice)["reasoning_effort"] as? String == "low")
        let review = try body(choice, tools: ["update_task"])
        #expect(review["reasoning_effort"] as? String == "low")
        #expect(review["max_tokens"] as? Int == 128)
        let driver = try body(choice, tools: ["click", "done"])
        #expect(driver["reasoning_effort"] as? String == "low")
        #expect(driver["max_tokens"] as? Int == 128)
        var other = choice
        other.baseURL = "http://127.0.0.1:42014/v1"
        #expect(try body(other)["reasoning_effort"] == nil)
        other = choice
        other.model += "-other"
        #expect(try body(other)["reasoning_effort"] == nil)
        other = choice
        other.source = "Ollama"
        #expect(try body(other)["reasoning_effort"] == nil)
        try effortInventory(choice, default: "off")
        #expect(try body(choice)["reasoning_effort"] == nil)
        try effortInventory(choice, options: ["on", "off"])
        #expect(try body(choice)["reasoning_effort"] == nil)
    }

    @Test func onlyAnExplicitEffortRejectionRetriesBeforeAnyStepEvent() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EffortResponse.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for message in ["Unsupported parameter: reasoning_effort", "Context length exceeded"] {
            let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:42015/v1",
                                     model: UUID().uuidString, source: "LM Studio")
            try effortInventory(choice)
            let attempts = Mutex<[Bool]>([])
            var client = ModelClient(choice: choice, key: nil)
            client.openStream = { request in
                let payload = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any]
                let hasHint = payload?["reasoning_effort"] as? String == "low"
                attempts.withLock { $0.append(hasHint) }
                var reply = URLRequest(url: URL(string: "wingsuit-fixture://step")!)
                if hasHint { reply.setValue(message, forHTTPHeaderField: "Test-Rejection") }
                return try await session.bytes(for: reply)
            }
            var events = [String]()
            do {
                for try await event in client.step(system: "", turns: []) {
                    switch event {
                    case .firstByte: events.append("first")
                    case .text(let text): events.append(text)
                    case .finished: events.append("finished")
                    default: Issue.record("Unexpected tool event")
                    }
                }
            } catch ModelError.provider(let status, let text) {
                #expect(status == 400 && text == "Context length exceeded")
            }
            let tried = attempts.withLock { $0 }
            if message.hasPrefix("Unsupported") {
                #expect(tried == [true, false])
                #expect(events == ["first", "Ready", "finished"])
                try effortInventory(choice)
                #expect(!LMStudio.StepEffort.requestsLow(choice))
            } else {
                #expect(tried == [true] && events.isEmpty)
                #expect(LMStudio.StepEffort.requestsLow(choice))
            }
        }
    }
}
