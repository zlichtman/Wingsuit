import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func keepNotesInTheirOwnSpace() throws {
        let bounds = CGRect(x: -1600, y: 130, width: 1600, height: 860)
        let bar = CGRect(x: -1050, y: 700, width: 500, height: 240)
        let first = CGRect(x: -380, y: 600, width: 340, height: 170)
        let second = Canvas.freeNoteFrame(first, in: bounds, avoiding: bar, occupied: [first])
        let third = Canvas.freeNoteFrame(first, in: bounds, avoiding: bar, occupied: [first, second])
        for frame in [second, third] {
            #expect(bounds.contains(frame))
            #expect(frame.size == first.size)
            #expect(!first.intersects(frame) && !bar.intersects(frame))
            #expect(Canvas.freeNoteFrame(frame, in: bounds, avoiding: bar, occupied: [first]) == frame)
            let close = Canvas.markFrame(for: frame)
            #expect(close.midX == frame.minX - NoteLook.inset && close.maxX < frame.minX)
            #expect(close.midY == frame.maxY - NoteLook.inset)
        }
        #expect(!second.intersects(third))
        let canvas = Canvas { $0(nil) }
        canvas.dismiss(Canvas.answer)
        canvas.say("Late token", streaming: true, beside: first)
        canvas.say("Later finish", streaming: false, beside: first)
        #expect(canvas.isEmpty)
        canvas.beginRequest()
        #expect(canvas.dismissed.isEmpty)
    }

    @Test func appEditsStayInTheRequestedApp() {
        var note = ActionArguments()
        note.kind = "note"
        note.text = "A draft"
        for words in ["Finish the body of the email", "Fill out the application with my résumé",
                      "Type a reply in the message field", "Write a note in Apple Notes"] {
            #expect(TaskProgress(words).presentationRefusal(note) != nil, "\(words)")
        }
        note.purpose = "requested_note"
        #expect(TaskProgress("Write the email as a sticky note").presentationRefusal(note) == nil)
        note.color = "invalid"
        #expect(TaskProgress("Create a shopping note").presentationRefusal(note) != nil)
        note.color = "#0A6FFF"
        #expect(TaskProgress("Create a blue note").presentationRefusal(note) == nil)
    }

    @Test func routeInformationQuestionsAndApprovalsSeparately() {
        #expect(Executor.Element(role: "AXButton", label: "Send email").approvalVerb == "Send")
        #expect(Executor.Element(role: "AXButton", label: "Submit application").approvalVerb == "Submit")
        #expect(Executor.Element(role: "AXButton", label: "Delete project").approvalVerb == "Delete")
        #expect(Executor.Element(role: "AXButton", label: "⚠︎ Untrusted button").approvalVerb == "Confirm")
    }

    @Test func searchInputDoesNotBecomeAnUnfinishedDraft() {
        let search = ToolCall(id: "query", name: "type_text", arguments: Data(#"{"text":"concert","intent":"enter_query","item":1}"#.utf8))
        let choose = ToolCall(id: "go", name: "click", arguments: Data(#"{"x":30,"y":70,"item":1}"#.utf8))
        for receipt in ["Not done: keyboard focus changed.", "Unverified: typed 7 characters key by key."] {
            var progress = TaskProgress("Find the concert and check the dates")
            progress.task.sawScreen()
            progress.record([ToolResult(id: search.id, name: search.name, text: receipt)], action: search, changed: false)
            #expect(progress.editProblem == nil && !progress.hasWritten)
            #expect(progress.task.parts.first?.verified == false)
            #expect(progress.editFailure(result: "field_edit") != nil)
            if receipt.hasPrefix("Unverified") {
                #expect(progress.refusal(for: search) != nil)
                #expect(progress.recovery?.contains("search") == true)
            }
            progress.record([ToolResult(id: choose.id, name: choose.name, text: "Clicked the matching result.")],
                            action: choose, changed: true)
            progress.task.sawScreen()
            #expect(progress.editFailure(result: "navigation") == nil)
            let finished = progress.task.conclude(message: "", incomplete: false, evidence: "The concert dates appear on the matching page.")
            #expect(finished)
        }
    }

    @Test func aSearchCannotResolveOrProveADraft() {
        var progress = TaskProgress("Draft a message and search for a venue")
        let draft = ToolCall(id: "draft", name: "type_text", arguments: Data(#"{"text":"venue","intent":"edit_draft"}"#.utf8))
        let query = ToolCall(id: "query", name: "type_text", arguments: Data(#"{"text":"venue","intent":"enter_query"}"#.utf8))
        progress.record([ToolResult(id: draft.id, name: draft.name, text: "Unverified: partial draft.")], action: draft, changed: true)
        #expect(progress.refusal(for: query) != nil)
        progress.record([ToolResult(id: query.id, name: query.name, text: "Verified: query entered.")], action: query, changed: true)
        #expect(progress.editProblem != nil && !progress.hasWritten)
        #expect(progress.refusal(for: draft) != nil)
    }

    @Test func anUnverifiedEditOnlyHoldsItsOwnPart() {
        var progress = TaskProgress("Fix the draft, then note the date")
        _ = progress.task.update(ActionArguments(parts: ["Fix the draft", "Note the date"], operation: "plan"))
        let write = ToolCall(id: "w", name: "type_text", arguments: Data(#"{"text":"Hello","item":1}"#.utf8))
        progress.record([ToolResult(id: write.id, name: write.name, text: "Unverified: typed text.")], action: write, changed: true)
        var note = ActionArguments()
        note.kind = "note"
        note.purpose = "requested_note"
        note.text = "Date"
        #expect(progress.presentationRefusal(note) == nil)
        #expect(progress.task.orderProblem(for: 2) == nil)
        #expect(progress.editBlocking(done: 2) == nil)
        #expect(progress.editBlocking(done: 1) != nil)
        progress.task.sawScreen()
        #expect(progress.editBlocking(done: 1) == nil)
        #expect(progress.task.update(ActionArguments(item: 1, operation: "done", evidence: "The draft reads Hello.")) == "Part 1 is done.")
        progress.resolveEdits(part: 1)
        #expect(progress.editProblem == nil)
        #expect(progress.refusal(for: write) != nil)
    }

    @Test func failedWritesCannotBeReportedAsFinished() {
        var record = TaskProgress("Finish the email body")
        #expect(record.editFailure(result: "field_edit") != nil)
        #expect(record.editFailure(result: "answer") == nil)
        let write = ToolCall(id: "field", name: "type_text", arguments: Data(#"{"text":"See you soon"}"#.utf8))
        let click = ToolCall(id: "click", name: "click", arguments: Data(#"{"x":80,"y":20}"#.utf8))
        func recordResponse(_ tool: ToolCall, _ text: String) {
            let result = ToolResult(id: tool.id, name: tool.name, text: text)
            record.record([result], action: tool, changed: true)
        }
        recordResponse(write, "Not done: a password field has the keyboard.")
        #expect(record.editProblem?.contains("Secure input") == true)
        recordResponse(click, "Clicked the editor.")
        #expect(record.editProblem != nil)
        recordResponse(write, "Unverified: typed text.")
        #expect(record.editProblem?.contains("partial") == true)
        recordResponse(write, "Verified: inserted 12 characters in the focused field.")
        #expect(record.editProblem == nil)
        recordResponse(ToolCall(id: "no", name: "show", arguments: Data()), "Not shown: Never substitute a note.")
        #expect(record.editFailure(result: "field_edit") == nil)
        #expect(NoteState(id: "n", text: "Green apples", color: nil).color == "#FFFFFF")
        #expect(NoteState(id: "n", text: "Apples", color: "#12ab34").color == "#12AB34")
    }

    /// Exercise the real loop with an undesirable stream. Nothing touches the desktop.
    @Test func noteRemainsWhileModelTriesToRestyleAndClearIt() async throws {
        let screen = try #require(NSScreen.screens.first)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = ControlSelfTest.fixture(historyFile: folder.appendingPathComponent("test.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        var calls = 0, questions = 0
        var messages = [String]()
        var receipts = [String]()
        runner.ask = { _ in questions += 1; return nil }
        runner.onMessage = { text, _, _ in messages.append(text) }
        runner.nextStep = { _, _, turns, _, _ in
            if case let .results(results, _, _, _) = turns.last { receipts += results.map(\.text) }
            calls += 1
            let tool: ToolCall
            switch calls {
            case 1: tool = ToolCall(id: "q", name: "ask_owner", arguments: Data(#"{"question":"Can I open another tab?"}"#.utf8))
            case 2: tool = ToolCall(id: "n1", name: "show", arguments: Data(#"{"id":"card","kind":"note","purpose":"requested_note","text":"Bananas"}"#.utf8))
            case 3: tool = ToolCall(id: "n2", name: "show", arguments: Data(##"{"id":"card","kind":"note","purpose":"requested_note","text":"Bananas!","color":"#ff3300"}"##.utf8))
            case 4: tool = ToolCall(id: "c", name: "clear", arguments: Data(#"{"id":"card"}"#.utf8))
            default: tool = ToolCall(id: "d", name: "done", arguments: Data(#"{"message":"Done."}"#.utf8))
            }
            return AsyncThrowingStream { continuation in
                continuation.yield(.text("Let me do this…"))
                continuation.yield(.callOpened(name: tool.name))
                continuation.yield(.callClosed(tool))
                continuation.yield(.finished(AgentReply(text: "", calls: [tool], anthropicContent: nil)))
                continuation.finish()
            }
        }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        runner.run("Make a shopping note with bananas", choice: choice, key: nil, screen: screen)
        for await issue in ended.stream { #expect(issue == nil) }
        #expect(questions == 0 && calls == 5)
        #expect(messages.isEmpty)
        #expect(receipts.contains { $0.hasPrefix("Practice: would show card.") })
        #expect(receipts.contains { $0.hasPrefix("Practice: would show card only once.") })
        #expect(!receipts.contains { $0.hasPrefix("Shown as ") })
        #expect(receipts.contains { $0.contains("Leave notes open") })

        // A premature "done" and a fallback overlay must not flash the email draft.
        calls = 0
        receipts.removeAll()
        runner.nextStep = { _, _, turns, _, _ in
            if case let .results(results, _, _, _) = turns.last { receipts += results.map(\.text) }
            calls += 1
            let reply: [ToolCall]
            switch calls {
            case 1:
                reply = [
                    ToolCall(id: "preface", name: "done", arguments: Data(#"{"message":"Drafting…"}"#.utf8)),
                    ToolCall(id: "wrong", name: "show", arguments: Data(#"{"kind":"note","text":"See you soon"}"#.utf8))
                ]
            case 2:
                reply = [ToolCall(id: "write", name: "type_text", arguments: Data(#"{"text":"See you soon"}"#.utf8))]
            default:
                reply = [ToolCall(id: "finish", name: "done", arguments: Data(#"{"message":"Ready for review."}"#.utf8))]
            }
            return AsyncThrowingStream { continuation in
                for call in reply {
                    continuation.yield(.callOpened(name: call.name))
                    continuation.yield(.callArguments(name: call.name, json: String(decoding: call.arguments, as: UTF8.self)))
                    continuation.yield(.callClosed(call))
                }
                continuation.yield(.finished(AgentReply(text: "", calls: reply, anthropicContent: nil)))
                continuation.finish()
            }
        }
        let completed = AsyncStream<String?>.makeStream()
        runner.onEnd = { completed.continuation.yield($0); completed.continuation.finish() }
        runner.run("Finish the body of the email with See you soon", choice: choice, key: nil, screen: screen)
        var problem: String?
        for await issue in completed.stream { problem = issue }
        #expect(calls == 3)
        #expect(receipts.contains { $0.contains("Never substitute a note") })
        if receipts.contains(where: { $0.contains("password field") }) {
            #expect(problem?.contains("Secure input") == true)
            #expect(messages.isEmpty)
        } else {
            #expect(problem == nil && messages == ["Ready for review."])
            #expect(receipts.contains { $0.hasPrefix("Would type 12 characters") }, "\(receipts)")
        }
    }
}
