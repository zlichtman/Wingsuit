import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func aSoleContentAnswerCanOmitItsIDButCannotStandInForAnAction() {
        var task = TaskRecord("Write a note")
        task.sawScreen()
        task.enqueue("Pears and plums", question: "What should it say?")
        let answer = ActionArguments(operation: "answer")
        _ = task.update(ActionArguments(operation: "answer", event: 8))
        #expect(task.pending?.id == 1)
        var ambiguous = task
        ambiguous.enqueue("Also add thyme")
        _ = ambiguous.update(answer)
        #expect(ambiguous.pending?.id == 1)
        _ = task.update(answer)
        #expect(task.pending == nil && task.events.first?.part == 1)
        let early = task.conclude(message: "Done", incomplete: false, answer: true)
        #expect(!early)
        task.observe(item: 1, action: "show", receipt: "Shown as note-1.")
        let final = task.conclude(message: "Ready", incomplete: false)
        #expect(final && task.parts.first?.evidence?.contains("Shown as") == true)
    }

    @Test(arguments: [true, false])
    func simpleContentAnswerGoesToTheFastModelOrPausesAfterTwoRejections(_ enabled: Bool) async throws {
        let screen = try #require(NSScreen.screens.first)
        let folder = Project.scratch("note-handoff")
        let f = ControlSelfTest.fixture(historyFile: folder.appending(path: "history.md"))
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.marks = { _ in [] }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.settle = { _ in }
        runner.driverModel = { enabled ? FastModel.local("helper", for: $0) : nil }
        runner.driverAvailable = { $0.choice.model == "helper" }
        let answer = "Pears, plums and peaches"
        runner.ask = { _ in answer }
        var models = [String]()
        var received = [String]()
        var last: TaskRecord?
        runner.onTaskChange = { last = $0 }
        runner.nextStep = { client, _, turns, _, _ in
            models.append(client.choice.model)
            if case let .results(results, _, _, _) = turns.last { received += results.map(\.name) }
            let name: String
            let fields: String
            if models.count == 1 {
                name = "ask_owner"
                fields = #"{"missing":"content","question":"What belongs on the list?"}"#
            } else if client.choice.model == "helper" {
                name = "draft_note"
                fields = #"{"decision":"answer","text":"• Pears\n• Plums\n• Peaches"}"#
            } else if !enabled && models.count < 6 {
                name = "update_task"
                fields = #"{"operation":"answer","event":24}"#
            } else {
                name = "done"
                fields = #"{"message":"List is ready."}"#
            }
            let call = ToolCall(id: "call-\(models.count)", name: name, arguments: Data(fields.utf8))
            return AsyncThrowingStream { output in
                output.yield(.callOpened(name: name))
                output.yield(.callClosed(call))
                output.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                output.finish()
            }
        }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "main", source: "LM Studio")
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Make a grocery list note", choice: choice, key: nil, screen: screen)
        }
        let section = try #require(f.history.sections().first)
        #expect(section.entries.filter { $0.kind == "answer" }.map(\.text) == [answer])
        #expect(section.runID == last?.id)
        let items = ChatTranscript(section).items
        if enabled {
            #expect(models == ["main", "helper", "main"])
            #expect(received == ["update_task", "show"])
            #expect(last?.events.first?.intent == .answer && last?.complete == true && problem == nil)
            #expect(section.recordedModels.contains("helper"))
        } else {
            #expect(models == ["main", "main", "main"])
            #expect(last?.pending?.id == 1 && last?.phase == .paused)
            #expect(problem?.contains("I heard your answer") == true)
            #expect(items.filter { $0.kind == .skipped }.count == 2)
        }
    }
}
