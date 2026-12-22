// Scripted streams and synthetic data only. No live input, keys, captures or model access.
import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func releaseAuditApproval() {
        let now = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        let id = UUID()
        for source in [OwnerWords.Source.typed(byOwnersHand: true), .spoken(echoCancelled: true)] {
            func route(_ answer: String) -> OwnerWords.Route {
                OwnerWords.reviewedRoute(answer, from: source, at: now, heardDuring: id, visible: id)
            }
            #expect(route("yes") == .approve)
            #expect(route("no") == .decline)
            for words in ["not sure", "not approved", "never send it", "never run it"] {
                let decision = route(words)
                #expect(decision != .approve, "\(source) • \(words)")
            }
        }
    }

    @Test func releaseAuditField() throws {
        let edit = try #require(FieldEdit(before: "Thursday", selection: NSRange(location: 0, length: 8), inserting: "Thu"))
        #expect(edit.matches("Thu"))
        #expect(!edit.matches("Thursday"), "Unchanged original is not proof of replacement")
        #expect(!edit.matches("Thu at noon"), "Unselected extra text is not an exact match")
    }

    @Test func releaseAuditProgress() {
        func write(_ task: inout TaskProgress, _ text: String, _ outcome: String) {
            let action = ToolCall(id: text, name: "type_text", arguments: Data("{\"text\":\"\(text)\"}".utf8))
            let result = ToolResult(id: text, name: action.name, text: outcome)
            task.record([result], action: action, changed: true)
        }
        var task = TaskProgress("Draft Hello in the message body and search for Paris")
        write(&task, "Hello", "Unverified: could not read the draft.")
        #expect(task.editFailure(result: "field_edit") != nil)
        var extra = task
        extra.redirect(["Also show a red circle"])
        #expect(extra.editFailure(result: "visual") != nil, "A non-conflicting addition must preserve an unresolved write")
        write(&task, "Paris", "Verified: inserted 5 characters in the focused field.")
        #expect(task.editFailure(result: "field_edit") != nil, "A different write must not resolve the draft")
    }

    @Test func releaseAuditTerminalEvidence() {
        // Compose the same evidence and decision helpers as Executor. Never connect to a terminal.
        let focus = AXUIElementCreateApplication(getpid())
        func row(_ text: String) -> TerminalPrompt {
            TerminalPrompt(pid: getpid(), focus: focus, ownerChange: nil, row: text)
        }
        let insertion = row("$ echo pwd").showsInsertion("pwd", after: row("$ echo "))
        let review = TerminalPrompt.question(app: "Fixture", line: insertion ? "pwd" : nil,
                                             ownerWords: "pwd", shortcut: nil)
        #expect(review != nil, "An appended fragment does not establish the whole command")
    }

    @Test func releaseAuditIncomplete() async throws {
        let screen = try #require(NSScreen.screens.first)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = ControlSelfTest.fixture(historyFile: folder.appendingPathComponent("fixture.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        runner.ask = { _ in nil }
        runner.nextStep = { _, _, _, _, _ in
            let tool = ToolCall(id: "d", name: "done", arguments: Data(#"{"result":"incomplete"}"#.utf8))
            return AsyncThrowingStream { stream in
                stream.yield(.callOpened(name: tool.name))
                stream.yield(.callClosed(tool))
                stream.yield(.finished(AgentReply(text: "", calls: [tool], anthropicContent: nil)))
                stream.finish()
            }
        }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        runner.run("Find the missing item", choice: choice, key: nil, screen: screen)
        for await problem in ended.stream {
            #expect(problem != nil, "An incomplete outcome must not return success")
        }
    }

    @Test func releaseAuditTextOnly() async throws {
        // Collect the exact text-only payload of the first probe, ending before model inference.
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        var prompts = Set<Data>()
        var count = 0
        for index in 0..<4 {
            var layout = ModelCheck.buttons
            layout.swapAt(0, index)
            let capture: ModelCheck.Step = { system, turns, _ in
                let content = ModelClient.chatMessages(turns, textOnly: true)
                if let data = try? JSONSerialization.data(withJSONObject: [system, content] as [Any], options: [.sortedKeys]) {
                    prompts.insert(data)
                    count += 1
                }
                return AsyncThrowingStream { $0.finish() }
            }
            try? await ModelCheck.run(choice: choice, key: nil, step: capture, layout: layout)
        }
        #expect(count == 4)
        #expect(prompts.count == 4, "Four different target positions need distinguishable instructions")
    }
}

extension AllChecks.ControlChecks {
    @Test func releaseAuditDriverTarget() throws {
        let planner = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
        let slot = CGPoint(x: 10, y: 50)
        let today = Executor.Mark(role: "button", label: "Today", center: slot)
        let month = Executor.Mark(role: "button", label: "Month", center: slot)
        let first = try #require(LocalDriver(planner: planner, model: "fast", request: "Click Today then Month",
                                            pointing: false, marks: [today]))
        let click = ToolCall(id: "second", name: "click", arguments: Data(#"{"x":10,"y":50}"#.utf8))
        #expect(first.repeats(click, marks: [today]))
        #expect(!first.repeats(click, marks: [month]), "A new verified control can occupy the same position")
    }

    @Test(arguments: [ProviderKind.anthropic, .openai])
    func onlyClaudeReusesAnExactPictureOfTheSameTarget(_ provider: ProviderKind) async throws {
        let screen = try #require(NSScreen.screens.first)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = ControlSelfTest.fixture(historyFile: folder.appending(path: "History.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.driverModel = { _ in nil }
        let grey = try ControlSelfTest.grey()
        var captures = 0
        runner.observe = { _, _ in
            let i = captures
            captures += 1
            // Same pixel sample throughout. Change a single encoded byte,
            // return to an older picture, change app, then change scope.
            return Sighting(displayID: grey.displayID, frame: grey.frame, scale: grey.scale,
                            image: grey.image, jpeg: Data((i == 2 || i == 3 ? "jpeG" : "jpeg").utf8),
                            capturedAt: .now, capturedFrontPID: i == 6 ? 22 : nil,
                            observedAppPID: i == 7 ? nil : (i >= 5 ? 22 : 11))
        }
        let updates = [#"{"operation":"plan","parts":["First","Second","Third"]}"#] +
            (1...3).flatMap { item in
                [#"{"operation":"doing","item":\#(item)}"#,
                 #"{"operation":"done","item":\#(item),"evidence":"Visible"}"#]
            }
        var calls = 0
        var images = [Bool]()
        runner.nextStep = { _, _, turns, _, _ in
            images.append(turns.last?.hasImage == true)
            if case .results(_, let image, let note, _) = turns.last {
                #expect(note.contains("Task record"))
                #expect(note.contains("identical to your last picture") == (image == nil))
            }
            let call = calls < updates.count
                ? ToolCall(id: "u\(calls)", name: "update_task", arguments: Data(updates[calls].utf8))
                : ToolCall(id: "d", name: "done", arguments: Data(#"{"result":"answer","message":"Ready"}"#.utf8))
            calls += 1
            return AsyncThrowingStream { stream in
                stream.yield(.callOpened(name: call.name))
                stream.yield(.callClosed(call))
                stream.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                stream.finish()
            }
        }
        let choice = ModelChoice(provider: provider, baseURL: provider.baseURL, model: "fixture", source: provider.name)
        let issue: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("First. Second. Third.", choice: choice, key: "fixture", screen: screen)
        }
        #expect(issue == nil && captures == 8)
        let duplicate = provider != .anthropic
        #expect(images == [true, duplicate, true, duplicate, true, true, true, true])
        if provider == .anthropic {
            #expect(runner.stepLog.read().map(\.pictureBytes) == [4, 4, 8, 8, 12, 16, 20, 24])
        }
    }

    @Test func releaseAuditTiming() async throws {
        let screen = try #require(NSScreen.screens.first)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = ControlSelfTest.fixture(historyFile: folder.appendingPathComponent("fixture.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [Executor.Mark(role: "button", label: "Today", center: CGPoint(x: 10, y: 50))] }
        runner.settle = { _ in try? await Task.sleep(for: .milliseconds(200)) }
        runner.ask = { _ in nil }
        var requests = 0
        var imageOnSecondRequest = false
        runner.nextStep = { _, _, turns, _, _ in
            requests += 1
            if requests == 2 {
                let body = ModelClient.chatMessages(turns, textOnly: false)
                if let bytes = try? JSONSerialization.data(withJSONObject: body) {
                    imageOnSecondRequest = String(decoding: bytes, as: UTF8.self).contains("image_url")
                }
            }
            let call = requests == 1
                ? ToolCall(id: "w", name: "wait", arguments: Data(#"{"seconds":0}"#.utf8))
                : ToolCall(id: "d", name: "done", arguments: Data(#"{"result":"answer","message":"Ready"}"#.utf8))
            return AsyncThrowingStream { stream in
                stream.yield(.callOpened(name: call.name))
                stream.yield(.callClosed(call))
                stream.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                stream.finish()
            }
        }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        let start = Moment.now
        let issue: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Wait, then say ready", choice: choice, key: nil, screen: screen)
        }
        let elapsed = (Moment.now - start).seconds
        #expect(issue == nil)
        let steps = runner.stepLog.read()
        try #require(steps.count == 2)
        let total = steps.reduce(0.0) { $0 + $1.seconds }
        let loggedPicture = steps[1].pictureBytes > 0
        print("Audit timing in seconds, wall = \(elapsed), summed steps = \(total), second picture bytes = \(steps[1].pictureBytes)")
        #expect(total <= elapsed + 0.03, "A single 200 ms settling interval must count only once")
        #expect(imageOnSecondRequest == loggedPicture, "Count images actually serialized on the wire")
    }
}
