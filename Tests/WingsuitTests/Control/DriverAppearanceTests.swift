import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var appearancePlanner: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
    }

    private func appearanceReply(_ calls: [ToolCall], text: String = "", truncated: Bool = false)
        -> AsyncThrowingStream<StepEvent, Error> {
        AsyncThrowingStream { stream in
            for call in calls { stream.yield(.callClosed(call)) }
            stream.yield(.finished(AgentReply(text: text, calls: calls, anthropicContent: nil, truncated: truncated)))
            stream.finish()
        }
    }

    @Test func appearanceProposalOnlyNominatesTheRequestedDesign() async throws {
        let examples: [(String, ComposerStyle)] = [
            ("Switch to the winged notch look.", .notch),
            ("Can you switch to the composer bar look?", .bar), ("Wingsuit, Mic.", .mic)
        ]
        for (words, style) in examples {
            let helper = try #require(LocalDriver.Appearance(
                planner: appearancePlanner, model: "fast", task: TaskRecord(words)))
            for (client, prompt, field) in [(helper.styleClient, helper.stylePrompt, "style"), (helper.client, helper.prompt, "intent")] {
                #expect(client.key == nil && client.choice.model == "fast" && client.webSearch == false)
                let request = try client.stepRequest(system: prompt, turns: helper.turns, webSearch: false, maxTokens: nil)
                let data = try #require(request.httpBody)
                let wire = String(decoding: data, as: UTF8.self)
                #expect(wire.contains(words) && !wire.contains("image_url") && !wire.contains("wingsuit_settings"))
                let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let tools = try #require(payload["tools"] as? [[String: Any]])
                #expect(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String } == ["composer_appearance"])
                let function = try #require(tools.first?["function"] as? [String: Any])
                let parameters = try #require(function["parameters"] as? [String: Any])
                #expect(parameters["required"] as? [String] == [field])
            }
            let proposal = ToolCall(id: "model", name: LocalDriver.Appearance.tool,
                                    arguments: try JSONEncoder().encode(["style": style.title.lowercased()]))
            let single = ToolCall(id: "intent", name: LocalDriver.Appearance.tool, arguments: Data(#"{"intent":"single"}"#.utf8))
            let accepted = await helper.acceptStyle(from: appearanceReply([proposal]))
            #expect(accepted)
            let calls = await helper.proposal(from: appearanceReply([single]))
            #expect(calls?.map(\.name) == ["wingsuit_settings"])
            let call = try #require(calls?.first)
            let args = try #require(TaskProgress.arguments(for: call))
            #expect(call.id != proposal.id && args.setting == "composer_style" && args.value == style.choice)
            let second = await helper.proposal(from: appearanceReply([single]))
            #expect(second == nil)
        }
    }

    @Test func appearanceProposalRejectsStaleOrUnsupportedTargets() async throws {
        let task = TaskRecord("Switch to Notch")
        func make(_ record: TaskRecord, pointing: Bool = false) -> LocalDriver.Appearance? {
            LocalDriver.Appearance(planner: appearancePlanner, model: "fast", task: record, pointing: pointing)
        }
        #expect(make(task, pointing: true) == nil)
        #expect(make(TaskRecord("Choose Mic or Bar")) == nil)
        #expect(make(TaskRecord("Show the barcode.")) == nil)
        #expect(LocalDriver.Appearance(planner: appearancePlanner, model: "", task: task) == nil)
        #expect(LocalDriver.Appearance(planner: appearancePlanner, model: "planner", task: task) == nil)
        var changed = task
        changed.enqueue("Something else")
        #expect(make(changed) == nil)
        var started = task
        started.observe(item: 1, action: "click", receipt: "Clicked.")
        #expect(make(started) == nil)
        func tool(_ json: String, name: String = LocalDriver.Appearance.tool) -> ToolCall {
            ToolCall(id: "model", name: name, arguments: Data(json.utf8))
        }
        let valid = tool(#"{"style":"notch"}"#)
        let injected = tool(#"{"setting":"spoken_replies","value":"off"}"#, name: "wingsuit_settings")
        for response in [appearanceReply([valid, injected]), appearanceReply([injected]),
                         appearanceReply([valid], text: "Done."), appearanceReply([valid], truncated: true),
                         appearanceReply([tool(#"{"intent":"single"}"#)]),
                         appearanceReply([tool(#"{"style":"mic"}"#)]),
                         appearanceReply([tool(#"{"style":"decline"}"#)]),
                         appearanceReply([tool(#"{"style":"notch","value":"mic"}"#)])] {
            let helper = try #require(make(task))
            let matched = await helper.acceptStyle(from: response)
            #expect(!matched)
            let result = await helper.proposal(from: appearanceReply([tool(#"{"intent":"single"}"#)]))
            #expect(result == nil)
        }
    }

    @Test func appearanceDefersCompoundWorkEvenWithMatchingStyle() async throws {
        func tool(_ json: String) -> ToolCall {
            ToolCall(id: "model", name: LocalDriver.Appearance.tool, arguments: Data(json.utf8))
        }
        let single = tool(#"{"intent":"single"}"#)
        for response in [appearanceReply([tool(#"{"intent":"multiple"}"#)]),
                         appearanceReply([tool(#"{"intent":"decline"}"#)]),
                         appearanceReply([tool(#"{"style":"mic"}"#)]),
                         appearanceReply([tool(#"{"intent":"single","style":"mic"}"#)]),
                         appearanceReply([single], truncated: true), appearanceReply([single, single])] {
            let helper = try #require(LocalDriver.Appearance(planner: appearancePlanner, model: "fast",
                task: TaskRecord("Switch to Mic and write a note.")))
            let matched = await helper.acceptStyle(from: appearanceReply([tool(#"{"style":"mic"}"#)]))
            #expect(matched)
            let proposal = await helper.proposal(from: response)
            #expect(proposal == nil)
            let retry = await helper.proposal(from: appearanceReply([single]))
            #expect(retry == nil)
        }
    }

    @Test func composerEvidenceRequiresMatchingLiveReadback() {
        var current = "winged mic"
        let settings = OwnSettings(read: { _ in current }, write: { _, _ in Issue.record("Readback wrote settings") },
                                   tell: { _ in Issue.record("Readback presented an alert") })
        let requested = ActionArguments(setting: "composer_style", value: "Winged Notch")
        #expect(settings.verifiedComposer(requested) == nil)
        current = "notch"
        #expect(settings.verifiedComposer(requested) == "Notch")
        #expect(settings.verifiedComposer(ActionArguments(setting: "composer_style")) == nil)
        #expect(settings.verifiedComposer(ActionArguments(setting: "position", value: "notch")) == nil)
    }

}
