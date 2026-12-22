import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private func requestedNote(_ text: String, id: String? = nil) -> ActionArguments {
        ActionArguments(text: text, kind: "note", purpose: "requested_note", id: id)
    }

    @Test func noteContentPreservesOrderQuantitiesAndUserCorrections() {
        var task = TaskProgress("Compras")
        let first = requestedNote("-  2 manzanas\r\n* té   verde", id: "first")
        task.noteShown(first, as: "first", anonymous: false)
        for duplicate in [" •2 manzanas\n\n  •  té\tverde  ", "2 manzanas\n té verde", "– 2 manzanas\n+ té verde"] {
            #expect(task.repeatsNote(duplicate))
            guard case .reuse("first") = task.notePlan(requestedNote(duplicate, id: "renamed")) else {
                Issue.record("A different bullet style or ID must not create another card.")
                continue
            }
        }
        for changed in ["- 3 manzanas\n- té verde", "té verde\n2 manzanas", "2 Manzanas\nté verde", "-2 manzanas\nté verde"] {
            #expect(!task.repeatsNote(changed))
            guard case .show(let revision) = task.notePlan(requestedNote(changed, id: "first")) else {
                Issue.record("A real content revision should update the existing card.")
                continue
            }
            #expect(revision.id == "first" && revision.text == changed)
        }
        var correction = requestedNote("3 manzanas\nté verde", id: "first")
        correction.color = "#ABCDEF"
        task.redirect(["3 manzanas, en azul"])
        guard case .show(let update) = task.notePlan(correction, editingExisting: true) else {
            Issue.record("The next owner intent was suppressed.")
            return
        }
        #expect(update.text == correction.text && update.color == correction.color)
        #expect(!task.repeatsNote(first.text ?? ""))
    }

    @Test func onlyConsecutiveAnonymousBulletItemsJoinTheSameList() {
        var task = TaskProgress("Shopping")
        task.noteShown(requestedNote("• Oranges"), as: "list", anonymous: true)
        guard case .show(let merged) = task.notePlan(requestedNote("- Pears")) else {
            Issue.record("Lost the second list item.")
            return
        }
        #expect(merged.id == "list" && merged.text == "• Oranges\n- Pears")
        task.noteShown(merged, as: "list", anonymous: true)
        guard case .reuse("list") = task.notePlan(requestedNote("* Pears")) else {
            Issue.record("Repeated list item was not suppressed.")
            return
        }
        var positioned = requestedNote("- Pears")
        positioned.x = 20
        positioned.y = 40
        for separate in [positioned, requestedNote("Weather"), requestedNote("• Rain", id: "weather"),
                         requestedNote("- Apples\n- Nuts")] {
            guard case .show(let card) = task.notePlan(separate) else {
                Issue.record("A separate note should be left alone.")
                continue
            }
            #expect(card.id == separate.id && card.text == separate.text)
        }
        task.redirect(["New request"])
        guard case .show(let fresh) = task.notePlan(requestedNote("- Pears")) else {
            Issue.record("A new request should start independently.")
            return
        }
        #expect(fresh.id == nil)
    }

    @Test func listMarkersAloneNeverProduceANote() async {
        let markers = " - \n  • \n * "
        #expect(TaskProgress("List").presentationRefusal(requestedNote(markers)) != nil)
        let canvas = Canvas { $0(nil) }
        canvas.dryRun = true
        let result = await canvas.show(html: "<p>empty</p>", in: .zero, kind: "note", plainText: markers)
        #expect(result.id == nil && result.message.contains("list markers"))
    }

    @Test func taskRunnerKeepsOneListAndDoesNotReadItBack() async throws {
        let screen = try #require(NSScreen.screens.first)
        let folder = Project.scratch("note-dedup")
        let fixture = ControlSelfTest.fixture(historyFile: folder.appendingPathComponent("history.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        var messages = [String]()
        runner.onMessage = { words, _, _ in messages.append(words) }
        let model = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        let endings: [(String, [String])] = [("- Apples\n- 2 Pears", []), ("3 items", ["3 items"])]
        for (answer, expected) in endings {
            messages.removeAll()
            let script = [
                ToolCall(id: "one", name: "show", arguments: Data(#"{"id":"fruit","kind":"note","purpose":"requested_note","text":"• Apples\n• Pears"}"#.utf8)),
                ToolCall(id: "two", name: "show", arguments: Data(#"{"id":"copy","kind":"note","purpose":"requested_note","text":"-  Apples\n* Pears"}"#.utf8)),
                ToolCall(id: "edit", name: "show", arguments: Data(#"{"id":"fruit","kind":"note","purpose":"requested_note","text":"• Apples\n• 2 Pears"}"#.utf8)),
                ToolCall(id: "end", name: "done", arguments: try JSONEncoder().encode(["result": "answer", "message": answer]))
            ]
            var receipts = [String]()
            var index = 0
            runner.nextStep = { _, _, turns, _, _ in
                if case let .results(results, _, _, _) = turns.last { receipts += results.map(\.text) }
                let call = script[min(index, script.count - 1)]
                index += 1
                return AsyncThrowingStream { stream in
                    stream.yield(.callClosed(call))
                    stream.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                    stream.finish()
                }
            }
            let issue: String? = await withCheckedContinuation { end in
                runner.onEnd = { end.resume(returning: $0) }
                runner.run("Make a fruit list and tell me how many items.", choice: model, key: nil, screen: screen)
            }
            #expect(issue == nil && index == 4)
            #expect(receipts.filter { $0 == "Practice: would show fruit." }.count == 2)
            #expect(receipts.contains { $0.contains("fruit only once") })
            #expect(!receipts.contains { $0.contains("would show copy") })
            #expect(messages == expected)
        }
    }
}
