import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ModelChecks {
    @Test func fastRequestsUseOnlyTheSelectedProviderAndProposalSchema() throws {
        let turn = AgentTurn.results([], image: nil, screenNote: "Candidate", ownerWords: ["Click Library"])
        for provider in ProviderKind.allCases where provider.needsKey {
            let id = provider == .anthropic ? "claude-opus-5-5" : "sample"
            let choice = ModelChoice(provider: provider, baseURL: provider.baseURL, model: id, source: provider.name)
            let client = ModelClient(choice: choice, key: "fixture", webSearch: true, allowedTools: ["click", "done"])
            #expect(!client.searchesThisStep(allowed: true))
            let request = try client.stepRequest(system: "Suggest", turns: [turn], webSearch: true, maxTokens: 4096)
            #expect(request.url?.host == provider.host)
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let openai = provider == .openai
            let messages = try #require(body[openai ? "input" : "messages"] as? [[String: String]])
            let tools = try #require(body["tools"] as? [[String: Any]])
            let claude = provider == .anthropic
            #expect(messages.compactMap { $0["role"] } == (claude || openai ? ["user"] : ["system", "user"]))
            #expect(messages.last?["content"] == "Candidate\nOwner request: Click Library")
            #expect(body["fallbacks"] == nil && request.value(forHTTPHeaderField: "anthropic-beta") == nil)
            #expect(body[claude ? "max_tokens" : openai ? "max_output_tokens" : "max_completion_tokens"] as? Int == 512)
            #expect(body["temperature"] == nil)
            let definitions = claude || openai ? tools : tools.compactMap { $0["function"] as? [String: Any] }
            #expect(definitions.compactMap { $0["name"] as? String } == ["click", "done"])
            let schema = try #require(definitions.first?[claude ? "input_schema" : "parameters"] as? [String: Any])
            let fields = try #require(schema["properties"] as? [String: Any])
            #expect(Set(fields.keys) == ["x", "y"])
        }
    }

    @Test func fastRequestsCannotCarryImagesOrPlannerHistory() {
        let turn = AgentTurn.results([], image: nil, screenNote: "Candidate")
        let result = ToolResult(id: "1", name: "click", text: "Private")
        let invalid: [[AgentTurn]] = [[], [.request(text: "Task", image: Data())], [turn, turn],
                                      [.results([], image: Data())], [.results([result], image: nil)]]
        for provider in ProviderKind.allCases where provider.needsKey {
            let choice = ModelChoice(provider: provider, baseURL: provider.baseURL, model: "fast", source: provider.name)
            let client = ModelClient(choice: choice, key: "fixture", allowedTools: [LocalDriver.Check.tool])
            for turns in invalid {
                let request = try? client.stepRequest(system: "Check", turns: turns, webSearch: false, maxTokens: nil)
                #expect(request == nil)
            }
            for menu: Set<String> in [["update_task"], ["type_text"], ["done"], ["draft_note"]] {
                let invalidClient = ModelClient(choice: choice, key: "fixture", allowedTools: menu)
                let request = try? invalidClient.stepRequest(system: "Check", turns: [turn], webSearch: false, maxTokens: nil)
                #expect(request == nil)
            }
            let chat = try? client.makeRequest(system: "Check", messages: [.init(role: .user, text: "Private")])
            #expect(chat == nil)
        }
    }
}
