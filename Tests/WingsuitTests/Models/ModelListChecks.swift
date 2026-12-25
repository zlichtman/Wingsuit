import Foundation
import WingsuitKernel
@testable import Wingsuit

/// Checks of which models are offered and how requests to them are written, with no server:
/// LM Studio's list and failure reasons, Muse's order and settings. The "get LM Studio ready"
/// step itself is checked against a stand-in LM Studio (LMStudioSelfTest).
@MainActor
enum ModelListChecks {
    static func run() {
        func check(_ name: String, _ passed: Bool) { WingsuitTests.check("models \(name)", passed) }

        // The synthetic list omits the draft helper. The picker excludes embeddings
        // and keeps text-only models that support tools.
        let native = Data(#"{"models":[{"type":"llm","key":"sample/vision-24b","display_name":"Sample Vision 24B","size_bytes":18250000000,"loaded_instances":[],"capabilities":{"vision":true,"trained_for_tool_use":true}},{"type":"llm","key":"sample-mini-mlx","display_name":"Sample Mini","size_bytes":11500000000,"loaded_instances":[{"id":"sample-mini-mlx"}],"capabilities":{"vision":true,"trained_for_tool_use":true}},{"type":"llm","key":"text-only","display_name":"Text Only","size_bytes":2500000000,"loaded_instances":[],"capabilities":{"vision":false,"trained_for_tool_use":true}},{"type":"embedding","key":"text-embedding-sample-v1","size_bytes":96200000,"loaded_instances":[]}]}"#.utf8)
        let list = LMStudio.parse(native) ?? []
        check("LM Studio's list is read", list.count == 4 && list[0].name == "Sample Vision 24B" && list[1].isLoaded)
        // A model that cannot see pictures is listed too: it works from the controls list.
        check("the picker gets every chat model that uses tools, loaded first",
              LMStudio.usable(list).map(\.key) == ["sample-mini-mlx", "sample/vision-24b", "text-only"])
        check("sizes read as the loading line says them", list[0].sizeText == "18 GB" && list[3].sizeText == "96 MB")
        let older = Data(#"{"data":[{"id":"sample-vision-24b-draft","type":"llm","state":"not-loaded"},{"id":"sample/vision-24b","type":"vlm","state":"loaded","capabilities":["tool_use"]}]}"#.utf8)
        check("LM Studio 0.3's list is read too", LMStudio.usable(LMStudio.parse(older) ?? []).map(\.key) == ["sample/vision-24b"])
        check("an OpenAI-style list is not taken for LM Studio's own",
              LMStudio.parse(Data(#"{"data":[{"id":"a","object":"model"}]}"#.utf8)) == nil)
        let memory = LMStudio.problem(loading: "Sample Vision 24B",
                                      output: "\u{1B}[31mError:\u{1B}[0m Model loading aborted due to insufficient system resources.",
                                      inTheWay: [list[1]])
        check("a load refused for memory names the model in the way",
              memory == .noMemory("Sample Vision 24B", inTheWay: [list[1]]) && memory.line.contains("while Sample Mini is loaded"))
        let two = LMStudio.Problem.noMemory("Sample Vision 24B", inTheWay: [list[1], list[2]]).line
        let three = LMStudio.Problem.noMemory("Sample Vision 24B", inTheWay: [list[1], list[2], list[3]]).line
        check("a reason naming several models reads properly",
              two.hasSuffix("while Sample Mini and Text Only are loaded.")
              && three.contains("while Sample Mini, Text Only and text-embedding-sample-v1 are loaded."))
        let crashed = LMStudio.problem(loading: "Sample Vision 24B", output: "Loading...\r[====]\nError: The model crashed while loading\n", inTheWay: [])
        check("another failed load gives LM Studio's own reason", crashed == .failed("Sample Vision 24B", detail: "The model crashed while loading"))
        check("LM Studio's address comes from the chat one", LMStudio.root(of: "http://127.0.0.1:1234/v1") == "http://127.0.0.1:1234")

        func body(_ request: URLRequest?) -> [String: Any] {
            request?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        }
        let museChoice = ModelChoice(provider: .meta, baseURL: ProviderKind.meta.baseURL, model: "muse-spark-1.3", source: "Meta Muse")
        let museClient = ModelClient(choice: museChoice, key: "test")
        let turns: [AgentTurn] = [.request(text: "go", image: Data("p".utf8))]
        let step = body(try? museClient.stepRequest(system: "s", turns: turns, webSearch: false, maxTokens: nil))
        check("a Muse step asks for low effort and one call", step["reasoning_effort"] as? String == "low"
              && step["parallel_tool_calls"] as? Bool == false)
        let chat = body(try? museClient.makeRequest(system: "s", messages: [ChatMessage(role: .user, text: "hi")]))
        check("a Muse chat answer asks for low effort", chat["reasoning_effort"] as? String == "low")
        let other = ModelClient(choice: ModelChoice(provider: .openai, baseURL: ProviderKind.openai.baseURL, model: "m", source: "OpenAI"), key: "test")
        let otherStep = body(try? other.stepRequest(system: "s", turns: turns, webSearch: false, maxTokens: nil))
        check("OpenAI is asked for low effort in its own format", (otherStep["reasoning"] as? [String: String]) == ["effort": "low"]
              && otherStep["parallel_tool_calls"] == nil && otherStep["reasoning_effort"] == nil)
    }
}
