import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var verificationPlanner: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
    }

    private func verificationReply(_ outcome: String, tool: String = LocalDriver.Check.tool,
                                   extraCall: Bool = false, truncated: Bool = false) -> AsyncThrowingStream<StepEvent, Error> {
        let call = ToolCall(id: "v", name: tool, arguments: Data(outcome.utf8))
        let calls = extraCall ? [call, call] : [call]
        return AsyncThrowingStream { stream in
            for call in calls { stream.yield(.callClosed(call)) }
            stream.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: nil, truncated: truncated)))
            stream.finish()
        }
    }

    @Test func localChecksUseOnlyStructuralChangesAndCannotAuthorizeAction() async throws {
        let identity = Executor.ControlIdentity(AXUIElementCreateApplication(getpid()))
        let other = Executor.ControlIdentity(AXUIElementCreateSystemWide())
        let old = Executor.Mark(role: "button", label: "PrivateFixture", center: CGPoint(x: 30, y: 45), identity: identity, structure: .tab)
        let new = Executor.Mark(role: "button", label: "SecondFixture", center: CGPoint(x: 50, y: 20), identity: other, structure: .tab)
        let call = ToolCall(id: "t", name: "click", arguments: Data(#"{"x":30,"y":45}"#.utf8))
        let receipt = ToolResult(id: "t", name: "click", text: "Clicked “PrivateFixture”.")
        func check(_ after: [Executor.Mark], model: String = "helper", action: ToolCall? = nil,
                   changed: Bool = true, front: Bool = true, receipt override: ToolResult? = nil) -> LocalDriver.Check? {
            LocalDriver.verification(using: FastModel.fixture(verificationPlanner, model), action: action ?? call,
                                     result: override ?? receipt, before: [old], after: after, changed: changed,
                                     navigationLabel: old.label, verifiedFront: front, nextControl: new.label)
        }
        #expect(check([new], model: "") == nil)
        #expect(check([new], model: "planner") == nil)
        #expect(check([new], changed: false) == nil)
        #expect(check([new], front: false) == nil)
        #expect(check([new], receipt: .init(id: "t", name: "click", text: "Not done: changed")) == nil)
        #expect(check([new], action: ToolCall(id: "t", name: "type_text", arguments: Data())) == nil)
        let verifier = try #require(check([new]))
        let body = try #require(try verifier.client.stepRequest(system: verifier.prompt, turns: verifier.turns,
                                                                 webSearch: false, maxTokens: nil).httpBody)
        let wire = String(decoding: body, as: UTF8.self)
        #expect(!wire.contains(old.label) && !wire.contains(new.label) && !wire.contains("image_url"))
        #expect(verifier.client.key == nil && verifier.client.webSearch == false)
        let payload = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let tools = try #require(payload["tools"] as? [[String: Any]])
        #expect(tools.count == 1 && (tools.first?["function"] as? [String: Any])?["name"] as? String == "report_effect")
        let positive = #"{"outcome":"observed"}"#
        let confirmed = await verifier.verdict(from: verificationReply(positive))
        #expect(confirmed == .confirmed)
        let rejected = await verifier.verdict(from: verificationReply(#"{"outcome":"unexpected"}"#))
        #expect(rejected == .unexpected)
        for events in [verificationReply(positive, tool: "click"), verificationReply(positive, extraCall: true),
                       verificationReply(positive, truncated: true), verificationReply(#"{"outcome":"observed","x":"12"}"#)] {
            let result = await verifier.verdict(from: events)
            #expect(result == .unavailable)
        }
        let risk = Executor.Mark(role: "button", label: "Send", center: CGPoint(x: 65, y: 70), identity: identity)
        for after in [[old], [new, new], [new, risk]] {
            let ambiguous = try #require(check(after))
            let result = await ambiguous.verdict(from: verificationReply(positive))
            #expect(result == .unexpected)
        }
    }

    @Test func navigationCheckCanFollowSuccessfulPlanUpdatesOnly() {
        let action = ToolCall(id: "press", name: "click", arguments: Data())
        let click = ToolResult(id: action.id, name: action.name, text: "Clicked “List”.")
        let plan = ToolResult(id: "plan", name: "update_task", text: "Part 2 is done.")
        let rejected = ToolResult(id: "bad", name: "update_task", text: "Not run: review the latest request.")
        #expect(StepReport.navigationReceipt(for: action, in: [click]) == click)
        #expect(StepReport.navigationReceipt(for: action, in: [plan, click]) == click)
        for batch in [[plan], [click, plan], [click, click], [rejected, click],
                      [ToolResult(id: "other", name: "click", text: click.text)],
                      [ToolResult(id: "earlier", name: "ask_owner", text: "Answered."), click]] {
            #expect(StepReport.navigationReceipt(for: action, in: batch) == nil)
        }
    }

    @Test func revisedNavigationNeedsANewPlannerNominationAndLocalPair() throws {
        let request = "Open the calendar"
        let revised = request + "\nOwner update: Open FixtureMonth"
        let identity = Executor.ControlIdentity(AXUIElementCreateApplication(getpid()))
        let item = Executor.Mark(role: "button", label: "FixtureMonth", center: CGPoint(x: 10, y: 15),
                                 identity: identity, structure: .tab)
        let local = try #require(FastModel.fixture(verificationPlanner, "small"))
        let remote = ModelChoice(provider: .openai, baseURL: ProviderKind.openai.baseURL, model: "remote", source: "OpenAI")
        let cloud = try #require(FastModel(planner: verificationPlanner, choice: remote, keyFor: { _ in "fixture" }))
        func offer(_ pair: FastModel, _ goal: String, _ hint: String?) -> LocalDriver? {
            LocalDriver.followup(using: pair, request: request, previous: "FixtureToday",
                                 marks: [item], nextControl: hint, revisedGoal: goal)
        }
        let proposed = try #require(offer(local, revised, item.label))
        guard case .results(_, nil, _, let words) = proposed.turns.first else {
            Issue.record("Expected a text-only navigation proposal")
            return
        }
        #expect(words == [revised])
        #expect(offer(local, revised, nil) == nil)
        #expect(offer(local, revised, "Unknown") == nil)
        #expect(offer(cloud, revised, item.label) == nil)
        #expect(offer(local, revised + String(repeating: "x", count: 1024), item.label) == nil)
    }

    @Test func followupRequiresOneFreshSafeNamedClick() {
        let identity = Executor.ControlIdentity(AXUIElementCreateApplication(getpid()))
        let item = Executor.Mark(role: "button", label: "FixtureMonth", center: CGPoint(x: 10, y: 15), identity: identity, structure: .tab)
        func proposal(_ marks: [Executor.Mark], hint: String? = nil, request: String = "Click FixtureToday then click FixtureMonth") -> LocalDriver? {
            LocalDriver.followup(using: FastModel.fixture(verificationPlanner, "small"), request: request, previous: "FixtureToday",
                                 marks: marks, nextControl: hint)
        }
        #expect(proposal([item]) != nil)
        var unknown = item
        unknown.structure = .unspecified
        #expect(proposal([unknown]) == nil)
        #expect(proposal([item], hint: item.label) != nil)
        #expect(proposal([item, item], hint: item.label) == nil)
        #expect(proposal([item], request: "Check today if useful") == nil)
        var missing = item
        missing.identity = nil
        #expect(proposal([missing]) == nil)
        for label in ["Delete", "Send", "Buy", "Confirm payment"] {
            let risk = Executor.Mark(role: "button", label: label, center: item.center, identity: identity)
            #expect(proposal([risk], hint: label) == nil)
        }
    }
}
