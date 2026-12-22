import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var notePlanner: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
    }

    private func noteProposal(_ decision: String, _ text: String) throws -> ToolCall {
        let bytes = try JSONEncoder().encode(["decision": decision, "text": text])
        return ToolCall(id: "untrusted", name: "draft_note", arguments: bytes)
    }

    private func noteEvents(_ calls: [ToolCall], text: String = "", truncated: Bool = false)
        -> AsyncThrowingStream<StepEvent, Error> {
        AsyncThrowingStream { stream in
            for call in calls { stream.yield(.callClosed(call)) }
            stream.yield(.finished(AgentReply(text: text, calls: calls, anthropicContent: nil, truncated: truncated)))
            stream.finish()
        }
    }

    @Test func noteDriverCanUseAContentAnswerWithoutSendingTheQuestionOrScreen() async throws {
        var task = TaskRecord("Put up a note for the garden.")
        task.sawScreen()
        task.enqueue("Mint and basil in this bed. Then thyme, thyme.", question: "PRIVATE_CONTEXT")
        task.sawScreen()
        let helper = try #require(LocalDriver.NaturalNote(planner: notePlanner, model: "fast", task: task,
                                                        afterContentQuestion: true))
        #expect(helper.client.choice.model == "fast" && helper.client.key == nil && helper.client.webSearch == false)
        let request = try helper.client.stepRequest(system: helper.prompt, turns: helper.turns, webSearch: false, maxTokens: nil)
        let bytes = try #require(request.httpBody)
        let wire = String(decoding: bytes, as: UTF8.self)
        #expect(wire.contains(task.original) && wire.contains("Mint and basil") && !wire.contains("PRIVATE_CONTEXT"))
        #expect(!wire.contains("image_url") && !wire.contains("type_text") && !wire.contains("update_task"))
        let payload = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let tools = try #require(payload["tools"] as? [[String: Any]])
        #expect(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String } == ["draft_note"])

        let words = "• Mint\n• Basil\n• Thyme"
        let draft = try noteProposal("answer", words)
        let proposal = await helper.proposal(from: noteEvents([draft]))
        let calls = try #require(proposal)
        #expect(calls.map(\.name) == ["update_task", "show"] && !calls.contains { $0.id == draft.id })
        let classification = try #require(TaskProgress.arguments(for: calls[0]))
        #expect(classification.operation == "answer" && classification.event == 1 && classification.item == 1)
        _ = task.update(classification)
        #expect(task.pending == nil && !task.complete)
        let show = try #require(TaskProgress.arguments(for: calls[1]))
        #expect(show.kind == "note" && show.text == words && show.purpose == "requested_note")
        #expect(show.id == nil && show.html == nil && show.color == nil && show.x == nil && show.y == nil)
        let second = await helper.proposal(from: noteEvents([draft]))
        #expect(second == nil)
    }

    @Test func noteDriverPreservesAmountsOrderAndWholeItemsAcrossLanguages() async throws {
        let task = TaskRecord("Crée une note : 2,5 kg de farine, café, 6 œufs.")
        let good = "• 2,5 kg de farine\n• Café\n• 6 œufs"
        for text in [good, "• 25 kg de farine\n• Café\n• 6 œufs", "• 2,5 kg de farine\n• 6 œufs",
                     "• 2,5\n• de farine\n• Café\n• 6 œufs",
                     "• 2,5 kg de farine\n• Café\n• 6 œufs\n• Sucre", "• 6 œufs\n• Café\n• 2,5 kg de farine"] {
            let helper = try #require(LocalDriver.NaturalNote(planner: notePlanner, model: "fast", task: task))
            let call = try noteProposal("note", text)
            let result = await helper.proposal(from: noteEvents([call]))
            if text == good {
                #expect(result?.map(\.name) == ["show"])
            } else {
                #expect(result == nil)
            }
        }
    }

    @Test func noteDriverDeclinesUnrelatedEventsAndUnsafeProposals() async throws {
        var task = TaskRecord("Make a note for the workshop.")
        func helper(_ answer: Bool) -> LocalDriver.NaturalNote? {
            LocalDriver.NaturalNote(planner: notePlanner, model: "fast", task: task, afterContentQuestion: answer)
        }
        #expect(helper(true) == nil)
        #expect(LocalDriver.NaturalNote(planner: notePlanner, model: "fast", task: TaskRecord("2 + 2?")) == nil)
        #expect(LocalDriver.NaturalNote(planner: notePlanner, model: "planner", task: task) == nil)
        #expect(LocalDriver.NaturalNote(planner: notePlanner, model: "fast", task: task, pointing: true) == nil)
        task.enqueue("Pencils, paper, and glue.", question: "Which supplies?")
        #expect(helper(false) == nil)
        let words = "Pencils\nPaper\nGlue"
        let answer = try noteProposal("answer", words)
        let extra = ToolCall(id: "x", name: "draft_note",
                             arguments: Data(#"{"decision":"answer","text":"Pencils, paper, and glue","html":"x"}"#.utf8))
        let action = ToolCall(id: "y", name: "click", arguments: Data(#"{"x":1,"y":1}"#.utf8))
        let wrong = try noteProposal("note", words)
        let decline = try noteProposal("decline", "")
        for events in [noteEvents([answer, action]), noteEvents([action]), noteEvents([extra]), noteEvents([wrong]),
                       noteEvents([decline]), noteEvents([answer], truncated: true), noteEvents([answer], text: "Done.")] {
            let driver = try #require(helper(true))
            let rejected = await driver.proposal(from: events)
            #expect(rejected == nil)
        }
        task.enqueue("Change the destination.")
        #expect(helper(true) == nil)
    }

    @Test func noteDriverWaitsForTheWholeProposalAndHonorsCancellation() async throws {
        for cancel in [true, false] {
            let helper = try #require(LocalDriver.NaturalNote(planner: notePlanner, model: "fast",
                                                            task: TaskRecord("Create a note: picnic tomorrow")))
            let events = AsyncThrowingStream<StepEvent, Error>.makeStream()
            events.continuation.yield(.callClosed(try noteProposal("note", "picnic tomorrow")))
            let started = ContinuousClock.now
            let request = Task { await helper.proposal(from: events.stream, timeout: .milliseconds(15)) }
            if cancel { request.cancel() }
            let proposal = await request.value
            #expect(ContinuousClock.now - started < .seconds(1))
            if !cancel {
                if case .terminated = events.continuation.yield(.firstByte) {
                    // A late model result cannot start or revise the note.
                } else { Issue.record("Timed-out stream still accepts events") }
            }
            events.continuation.finish()
            #expect(proposal == nil)
        }
    }
}
