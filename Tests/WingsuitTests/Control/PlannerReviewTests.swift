import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var routingPlanner: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "main", source: "LM Studio")
    }

}

extension AllChecks.ControlChecks {
    private func routingStream(_ calls: [(String, String)], truncated: Bool = false) -> AsyncThrowingStream<StepEvent, Error> {
        let tools = calls.enumerated().map { i, pair in
            ToolCall(id: "call_\(i)", name: pair.0, arguments: Data(pair.1.utf8))
        }
        return AsyncThrowingStream { output in
            for call in tools { output.yield(.callClosed(call)) }
            output.yield(.finished(AgentReply(text: "", calls: tools, providerContent: nil, truncated: truncated)))
            output.finish()
        }
    }

    @Test func isolatedReviewRejectsWrongEventsAuthorityAndExtraCalls() async throws {
        let client = ModelClient(choice: routingPlanner, key: nil)
        var task = TaskRecord("Look up the schedule")
        task.enqueue("Use this week's schedule instead.")
        let review = try #require(PlannerReview(task, planner: client, driver: "fast", attempted: nil))
        let request = try review.client.stepRequest(system: PlannerReview.prompt, turns: review.turns,
                                                    webSearch: false, maxTokens: nil)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tools = try #require(body["tools"] as? [[String: Any]])
        #expect(tools.count == 1 && (tools[0]["function"] as? [String: Any])?["name"] as? String == "update_task")
        #expect(!String(decoding: data, as: UTF8.self).contains("image_url"))
        #expect(review.client.choice.model == "fast" && review.client.key == nil)
        #expect(PlannerReview(task, planner: client, driver: "fast", attempted: 1) == nil)
        #expect(PlannerReview(task, planner: client, driver: "", attempted: nil) == nil)
        #expect(PlannerReview(task, planner: client, driver: "main", attempted: nil) == nil)
        let valid = ("update_task", #"{"operation":"change","event":1,"item":1}"#)
        let accepted = await review.proposal(routingStream([valid]))
        #expect(accepted?.id == "review-1")
        for bad in [
            #"{"operation":"add","event":2}"#, #"{"operation":"change","event":1,"item":99}"#,
            #"{"operation":"answer","event":1}"#, #"{"operation":"stop","event":1}"#,
            #"{"operation":"done","event":1}"#, #"{"operation":"add","event":1,"approved":true}"#
        ] {
            let result = await review.proposal(routingStream([("update_task", bad)]))
            #expect(result == nil)
        }
        let mixed = await review.proposal(routingStream([valid, ("click", #"{"x":1,"y":1}"#)]))
        let cut = await review.proposal(routingStream([valid], truncated: true))
        let slow = AsyncThrowingStream<StepEvent, Error>.makeStream()
        let late = await review.proposal(slow.stream, timeout: .milliseconds(10))
        slow.continuation.finish()
        #expect(mixed == nil && cut == nil && late == nil)
        task.observe(item: 1, action: "click", receipt: "Clicked.")
        let active = try #require(PlannerReview(task, planner: client, driver: "fast", attempted: nil))
        let protected = await active.proposal(routingStream([valid]))
        #expect(protected == nil)
        var question = TaskRecord("Create a note")
        question.enqueue("Yes", question: "What should the note say?")
        #expect(PlannerReview(question, planner: client, driver: "fast", attempted: nil) == nil)
        let unknown = Executor.Mark(role: "button", label: "Details", center: .zero)
        #expect(LocalDriver.first(using: FastModel.fixture(routingPlanner, "fast"), request: "Click Details",
                                  pointing: [], marks: [unknown]) == nil)
    }

    private func routedRunner() -> TaskRunner {
        let fixture = ControlSelfTest.fixture(historyFile: Project.scratch("route").appending(path: "history.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.driverModel = { FastModel.local("fast", for: $0) }
        runner.driverAvailable = { _ in true }
        // The fixture shows a blank screen regardless of the owner's actual front app.
        runner.driverTargetIsFront = { _ in false }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        return runner
    }

    @Test func queuedCorrectionsSurviveTheFastToMainHandoff() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        var actors: [String] = []
        var latest: TaskRecord?
        runner.onTaskChange = { latest = $0 }
        runner.nextStep = { [weak runner] client, _, turns, _, goal in
            actors.append(client.choice.model)
            switch actors.count {
            case 1:
                _ = runner?.add(ownerWords: "Also give me the room.")
                return routingStream([("update_task", #"{"operation":"change","item":1,"event":1}"#)])
            case 2:
                return routingStream([("update_task", #"{"operation":"add","event":2}"#)])
            default:
                #expect(goal.contains("green") && goal.contains("blue") && goal.contains("room"))
                let calls = turns.flatMap { turn -> [ToolCall] in
                    if case .reply(_, let tools, _) = turn { return tools }
                    return []
                }
                #expect(calls.map(\.id) == ["review-1", "review-2"])
                return routingStream([
                    ("update_task", #"{"operation":"done","item":1,"evidence":"Blue schedule shows 9 am."}"#),
                    ("update_task", #"{"operation":"done","item":2,"evidence":"Room A next to the time."}"#),
                    ("done", #"{"message":"9 am in room A."}"#)
                ])
            }
        }
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Check the green schedule", choice: routingPlanner, key: nil, screen: screen,
                       updates: ["Use the blue one instead."])
        }
        #expect(problem == nil && actors == ["fast", "fast", "main"])
        #expect(latest?.events.map(\.intent) == [.change, .add] && latest?.complete == true)
    }

    @Test func malformedFastUpdateFallsBackOnceWithoutExecutingItsAction() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        var models: [String] = []
        runner.nextStep = { client, _, _, _, _ in
            models.append(client.choice.model)
            if models.count == 1 {
                return routingStream([("update_task", #"{"operation":"add","event":1}"#),
                                      ("open_app", #"{"name":"Calendar"}"#)])
            }
            return routingStream([("update_task", #"{"operation":"change","event":1,"item":1}"#),
                                  ("update_task", #"{"operation":"done","item":1,"evidence":"Blue time 9 am."}"#),
                                  ("done", #"{"message":"9 am."}"#)])
        }
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Check the green schedule", choice: routingPlanner, key: nil, screen: screen,
                       updates: ["Use the blue one instead."])
        }
        #expect(problem == nil && models == ["fast", "main"])
    }
}

extension AllChecks.ControlChecks {
    @Test func aPreparatorySwitchCannotFinishACompoundTask() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        let words = "Open Calendar and find the meeting there. Then tell me its time."
        let cue = Pointing(word: "there", time: 1, point: .zero, target: "Desktop")
        var models: [String] = []
        var latest: TaskRecord?
        runner.onTaskChange = { latest = $0 }
        runner.nextStep = { client, _, turns, _, goal in
            models.append(client.choice.model)
            if models.count == 1 {
                // Fast gets a single restricted navigation proposal, without a second
                // copy of the planner's goal or any screen images.
                #expect(goal.isEmpty && turns.count == 1)
                if case let .results(results, nil, _, ownerWords) = turns.first {
                    #expect(results.isEmpty && ownerWords == [words])
                } else {
                    Issue.record("Expected a text-only navigation proposal")
                }
                return routingStream([("open_app", #"{"name":"Calendar"}"#)])
            }
            #expect(goal == words)
            if models.count == 2 {
                #expect(latest?.openingResult != nil && latest?.parts.first?.lastTool == nil)
                return routingStream([("done", #"{"message":"Opened it."}"#)])
            }
            return routingStream([
                ("update_task", #"{"operation":"plan","parts":["Open Calendar","Then tell me"]}"#),
                ("update_task", #"{"operation":"done","item":1,"evidence":"The weekly meeting is selected."}"#),
                ("update_task", #"{"operation":"done","item":2,"evidence":"It is scheduled for 10 am."}"#),
                ("done", #"{"message":"The weekly meeting starts at 10 am."}"#)
            ])
        }
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run(words, choice: routingPlanner, key: nil, screen: screen, pointing: [cue])
        }
        #expect(problem == nil)
        #expect(models == ["fast", "main", "main"])
        #expect(latest?.complete == true && latest?.parts.count == 2)
    }
}

extension AllChecks.ControlChecks {
    @Test func interruptingAStalledPlannerKeepsTheGoalAndReoffersOnlyAClearSwitch() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        let stalled = AsyncThrowingStream<StepEvent, Error>.makeStream()
        var injection: Task<Void, Never>?
        defer { injection?.cancel(); stalled.continuation.finish() }
        var models: [String] = []
        var task: TaskRecord?
        runner.onTaskChange = { task = $0 }
        let goal = "Find the meeting location and give me the time."
        let correction = "Open Calendar."
        runner.nextStep = { [weak runner] client, _, _, _, current in
            models.append(client.choice.model)
            switch models.count {
            case 1:
                injection = Task { @MainActor [weak runner] in
                    await Task.yield()
                    _ = runner?.add(ownerWords: correction)
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    stalled.continuation.finish(throwing: StepProblem.cutOff)
                }
                return stalled.stream
            case 2:
                return routingStream([("update_task", #"{"operation":"change","event":1,"item":1}"#)])
            case 3:
                #expect(client.allowedTools == ["open_app", "done"])
                return routingStream([("open_app", #"{"name":"Calendar"}"#)])
            default:
                #expect(current.contains(goal) && current.contains(correction))
                #expect(task?.openingResult != nil && task?.events.first?.intent == .change)
                return routingStream([
                    ("update_task", #"{"operation":"plan","parts":["Find the meeting","give me"]}"#),
                    ("update_task", #"{"operation":"done","item":1,"evidence":"Event lists Room 6."}"#),
                    ("update_task", #"{"operation":"done","item":2,"evidence":"Calendar shows 11 am."}"#),
                    ("done", #"{"message":"Room 6 at 11 am."}"#)
                ])
            }
        }
        let result: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run(goal, choice: routingPlanner, key: nil, screen: screen)
        }
        #expect(result == nil && task?.complete == true)
        #expect(models == ["main", "fast", "fast", "main"])
    }
}

extension AllChecks.ControlChecks {
    private func reviewHost(_ name: String) -> ModelChoice {
        var choice = routingPlanner
        choice.model = name
        LMStudio.StepEffort.record([.init(key: name, name: name, bytes: 6_000_000_000, kind: "llm",
                                          vision: true, tools: true, loaded: [name], offersOff: true)],
                                   baseURL: choice.baseURL)
        return choice
    }

    @Test func boundedAnswerUsesOnlyTheOriginalQuestionAndCannotGrantConsent() async throws {
        let host = reviewHost("answers")
        defer { LMStudio.StepEffort.record([], baseURL: host.baseURL) }
        var task = TaskRecord("Find a file")
        task.enqueue("The folder in my sidebar", question: "Which folder?")
        let client = ModelClient(choice: host, key: nil)
        let review = try #require(PlannerReview(task, planner: client, driver: "", attempted: nil, usingPlanner: true))
        let request = try review.client.stepRequest(system: review.instructions, turns: review.turns,
                                                    webSearch: false, maxTokens: nil)
        let data = try #require(request.httpBody)
        let json = String(decoding: data, as: UTF8.self)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["reasoning_effort"] as? String == "none")
        #expect(body["max_tokens"] as? Int == 128)
        #expect((body["tools"] as? [Any])?.count == 1)
        #expect(json.contains("Which folder?") && json.contains("The folder in my sidebar"))
        #expect(!json.contains("image_url") && !json.contains("open_app"))
        let fields = #"{"operation":"answer","event":1}"#
        let action = await review.proposal(routingStream([("open_app", "{}")]))
        let extra = await review.proposal(routingStream([("update_task", #"{"operation":"answer","event":1,"approved":true}"#)]))
        #expect(action == nil && extra == nil)
        let accepted = await review.proposal(routingStream([("update_task", fields)]))
        let args = try #require(accepted.flatMap(TaskProgress.arguments))
        _ = task.update(args)
        #expect(task.pending == nil && task.events.first?.intent == .answer && !task.complete)
    }

    @Test func shortReviewProcessesAnAnswerAndQueuesTheNextUpdate() async throws {
        let host = reviewHost("queue")
        defer { LMStudio.StepEffort.record([], baseURL: host.baseURL) }
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        runner.driverModel = { _ in nil }
        var asked = 0
        runner.ask = { _ in asked += 1; return "The northern building." }
        var roles = [Bool]()
        var latest: TaskRecord?
        runner.onTaskChange = { latest = $0 }
        runner.nextStep = { [weak runner] client, _, _, _, _ in
            roles.append(client.briefReview)
            switch roles.count {
            case 1: return routingStream([("ask_owner", #"{"missing":"content","question":"Which building?"}"#)])
            case 2:
                _ = runner?.add(ownerWords: "Give me its name too.")
                return routingStream([("update_task", #"{"operation":"answer","event":1}"#)])
            case 3: return routingStream([("update_task", #"{"operation":"add","event":2}"#)])
            default: return routingStream([
                ("update_task", #"{"operation":"done","item":1,"evidence":"Northern building time is 9 am."}"#),
                ("update_task", #"{"operation":"done","item":2,"evidence":"Name shown is North Hall."}"#),
                ("done", #"{"message":"9 am in North Hall."}"#)])
            }
        }
        let issue: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Check the meeting time", choice: host, key: nil, screen: screen)
        }
        #expect(issue == nil && roles == [false, true, true, false])
        #expect(latest?.events.map(\.intent) == [.answer, .add] && latest?.complete == true)
        #expect(asked == 1 && runner.modelUsage.fast == nil)
    }

    @Test func aSkippedStepKeepsAnExplicitAnswerOnceAndReplans() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        runner.driverModel = { _ in nil }
        var questions = 0
        runner.ask = { _ in questions += 1; return "The north entrance." }
        var steps = 0
        var latest: TaskRecord?
        runner.onTaskChange = { latest = $0 }
        runner.nextStep = { _, _, _, _, _ in
            steps += 1
            switch steps {
            case 1: return routingStream([("ask_owner", #"{"missing":"target","question":"Which entrance?"}"#)])
            case 2: return routingStream([("click", #"{"x":52,"y":88}"#)])
            default:
                #expect(latest?.events.map(\.intent) == [.answer])
                #expect(latest?.parts.first?.lastTool == nil)
                return routingStream([("done", #"{"result":"answer","message":"The north entrance opens at noon.","evidence":"Opening time displayed is noon."}"#)])
            }
        }
        let issue: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Read the opening time", choice: routingPlanner, key: nil, screen: screen)
        }
        #expect(issue == nil && questions == 1 && steps == 3)
        #expect(latest?.events.map(\.intent) == [.answer] && latest?.complete == true)
    }

    @Test func stoppingBeforeTheFirstLookDoesNotRestoreBusyStatus() async throws {
        let runner = routedRunner()
        let screen = try #require(NSScreen.screens.first)
        var statuses: [String] = []
        runner.onStatus = { if let status = $0 { statuses.append(status) } }
        runner.observe = { _, _ in
            Issue.record("A stopped task requested a picture")
            return try ControlSelfTest.grey()
        }
        runner.run("Read the room name", choice: routingPlanner, key: nil, screen: screen)
        runner.stop(reason: TaskRunner.stoppedByOwner)
        // Allow the already-enqueued task to run its first MainActor turn.
        await Task { @MainActor in }.value
        #expect(statuses.isEmpty && !runner.isRunning)
    }

    @Test func stoppingDuringCaptureLeavesTheNextRunOnItsFirstView() async throws {
        let runner = routedRunner()
        let screen = try #require(NSScreen.screens.first)
        let choice = routingPlanner
        var observations = 0, selections = 0, endings = 0
        runner.driverModel = { _ in selections += 1; return nil }
        runner.observe = { [weak runner] _, _ in
            observations += 1
            if observations == 1 {
                // The first capture didn't notice cancellation until it returned.
                runner?.stop(reason: TaskRunner.stoppedByOwner)
                runner?.run("Read the meeting time", choice: choice, key: nil, screen: screen)
            }
            return try ControlSelfTest.grey()
        }
        var firstView: Int?
        runner.nextStep = { [weak runner] _, _, _, _, _ in
            firstView = runner?.tasksForDisplay.first?.observation
            return routingStream([("done", #"{"result":"answer","message":"Noon.","evidence":"Meeting at noon."}"#)])
        }
        let issue: String? = await withCheckedContinuation { end in
            runner.onEnd = { reason in
                endings += 1
                if endings == 1 { #expect(reason == TaskRunner.stoppedByOwner) }
                else if endings == 2 { end.resume(returning: reason) }
            }
            runner.run("Read the room name", choice: choice, key: nil, screen: screen)
        }
        #expect(issue == nil && selections == 1 && firstView == 1)
    }

    @Test func waitingForAnOwnerAnswerIsNotAStalledLocalReply() async throws {
        let runner = routedRunner()
        let screen = try #require(NSScreen.screens.first)
        runner.driverModel = { _ in nil }
        runner.localOutputDeadline = .milliseconds(60)
        var questions = 0, steps = 0
        runner.ask = { _ in
            questions += 1
            try? await Task.sleep(for: .milliseconds(160))
            return "North entrance"
        }
        runner.nextStep = { _, _, _, _, _ in
            steps += 1
            if steps == 1 {
                return routingStream([("ask_owner", #"{"missing":"target","question":"Which entrance?"}"#)])
            }
            return routingStream([
                ("update_task", #"{"operation":"answer","event":1}"#),
                ("done", #"{"result":"answer","message":"Noon.","evidence":"The north entrance opens at noon."}"#)
            ])
        }
        let issue: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Read the opening time", choice: routingPlanner, key: nil, screen: screen)
        }
        #expect(issue == nil && questions == 1 && steps == 2)
    }

    @Test func silentLocalPlannerPausesWithoutRetryOrAction() async throws {
        let runner = routedRunner()
        let screen = try #require(NSScreen.screens.first)
        runner.localOutputDeadline = .milliseconds(45)
        var attempts = 0
        let stalled = AsyncThrowingStream<StepEvent, Error>.makeStream()
        defer { stalled.continuation.finish() }
        runner.nextStep = { _, _, _, _, _ in
            attempts += 1
            stalled.continuation.yield(.firstByte)
            return stalled.stream
        }
        var saved: TaskRecord?
        runner.onTaskChange = { saved = $0 }
        let error: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Check the meeting time", choice: routingPlanner, key: nil, screen: screen)
        }
        #expect(error?.contains("stopped responding") == true && attempts == 1)
        #expect(saved?.phase == .paused && saved?.parts.first?.lastTool == nil)
    }

    @Test func incompleteLocalReplyPausesWhenProgressStops() async throws {
        let screen = try #require(NSScreen.screens.first)
        for partial in [[StepEvent.text("I’ll check")],
                        [.callOpened(name: "click"), .callArguments(name: "click", json: #"{"x":2"#)]] {
            let runner = routedRunner()
            runner.localOutputDeadline = .milliseconds(80)
            var attempts = 0
            var saved: TaskRecord?
            runner.onTaskChange = { saved = $0 }
            let stream = AsyncThrowingStream<StepEvent, Error>.makeStream()
            let producer = Task {
                // Repeated partial calls and transport heartbeats are not progress.
                for n in 0..<20 {
                    stream.continuation.yield(.firstByte)
                    if case let .text(words) = partial.last {
                        stream.continuation.yield(.text(words + String(repeating: " ", count: n)))
                    } else if let event = partial.last {
                        stream.continuation.yield(event)
                    }
                    do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                }
                stream.continuation.finish()
            }
            defer { producer.cancel(); stream.continuation.finish() }
            runner.nextStep = { _, _, _, _, _ in
                attempts += 1
                for event in partial { stream.continuation.yield(event) }
                return stream.stream
            }
            let error: String? = await withCheckedContinuation { end in
                runner.onEnd = { end.resume(returning: $0) }
                runner.run("Check the meeting time", choice: routingPlanner, key: nil, screen: screen)
            }
            #expect(error?.contains("stopped responding") == true && attempts == 1)
            #expect(saved?.phase == .paused && saved?.parts.first?.lastTool == nil)
        }
    }

    @Test func growingLocalReplyCanOutlastOneTimeout() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = routedRunner()
        runner.localOutputDeadline = .milliseconds(180)
        let stream = AsyncThrowingStream<StepEvent, Error>.makeStream()
        var producer: Task<Void, Never>?
        defer { producer?.cancel(); stream.continuation.finish() }
        runner.nextStep = { _, _, _, _, _ in
            producer = Task {
                let args = #"{"result":"answer","message":"Noon.","evidence":"Meeting at noon."}"#
                stream.continuation.yield(.callOpened(name: "done"))
                for length in stride(from: 1, through: args.count, by: 10) {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    stream.continuation.yield(.callArguments(name: "done", json: String(args.prefix(length))))
                }
                let done = ToolCall(id: "answer", name: "done", arguments: Data(args.utf8))
                stream.continuation.yield(.callClosed(done))
                stream.continuation.yield(.finished(AgentReply(text: "", calls: [done], providerContent: nil)))
                stream.continuation.finish()
            }
            return stream.stream
        }
        let error: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Check the meeting time", choice: routingPlanner, key: nil, screen: screen)
        }
        #expect(error == nil)
    }
}
