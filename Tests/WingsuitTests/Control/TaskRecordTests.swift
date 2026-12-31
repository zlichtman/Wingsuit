import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func waitReceiptsDistinguishQuietFromTimeoutAndInterruption() {
        #expect(StepReport.state(of: ScreenWait.Result.quiet.rawValue, interrupted: false) == .done)
        #expect(StepReport.state(of: ScreenWait.Result.timeout.rawValue, interrupted: false) == .notDone)
        #expect(StepReport.state(of: ScreenWait.Result.interrupted.rawValue, interrupted: false) == .interrupted)
    }

    @Test func aClaimOfSuccessOrElapsedTimeCannotCloseTheJob() {
        var task = TaskRecord("Render the video")
        task.sawScreen()
        let claimed = task.conclude(message: "Done", incomplete: false)
        #expect(!claimed)
        task.observe(item: 1, action: "wait_until", receipt: ScreenWait.Result.quiet.rawValue)
        task.sawScreen()
        let waited = task.conclude(message: "Done", incomplete: false, answer: true)
        #expect(!waited)
        let verified = task.conclude(message: "", incomplete: false, evidence: "Render complete at 100%")
        #expect(verified)
    }

    private func updateTask(_ operation: String, item: Int? = nil, event: Int? = nil,
                            evidence: String? = nil, parts: [String]? = nil) -> ActionArguments {
        ActionArguments(item: item, parts: parts, operation: operation, event: event, evidence: evidence)
    }

    private func taskFixture() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "Wingsuit-Task-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder.appending(path: "History.md")
    }

    @Test func taskPartsRetainOwnerWordsAndNeedIndividualEvidence() {
        let original = "Find the list, then open the matching album."
        var task = TaskRecord(original)
        _ = task.update(updateTask("plan", parts: ["Find", "invented"]))
        #expect(task.parts.count == 1)
        _ = task.update(updateTask("plan", parts: ["Find", "open"]))
        #expect(task.open == [1, 2] && task.parts.map(\.text).joined() == original)
        let done = updateTask("done", item: 1, evidence: "List visible")
        _ = task.update(done)
        #expect(task.parts.first?.status == .todo)
        task.sawScreen()
        task.observe(item: 1, action: "click", receipt: "Unverified: focus changed")
        _ = task.update(done)
        #expect(task.parts.first?.status == .doing)
        task.observe(item: 1, action: "click", receipt: "Verified: list opened")
        task.sawScreen()
        for text in ["  ", String(repeating: "a", count: 501)] {
            _ = task.update(updateTask("done", item: 1, evidence: text))
            #expect(task.open == [1, 2])
        }
        _ = task.update(done)
        #expect(task.open == [2] && task.parts.first?.evidence?.contains("List visible") == true)
        let early = task.conclude(message: "All done", incomplete: false)
        #expect(!early)
        _ = task.update(updateTask("blocked", item: 2))
        #expect(!task.complete)
        _ = task.update(updateTask("blocked", item: 2, evidence: "No matching album"))
        #expect(task.complete && task.blocked.map(\.id) == [2])
    }

    @Test func ownerEventsAreOrderedAndAReplanCannotEraseACorrection() {
        var task = TaskRecord("Play Morning Lights in Spotify")
        task.sawScreen()
        _ = task.update(updateTask("done", item: 1, evidence: "Player shows Morning Lights"))
        task.enqueue("Yes", question: "Is this the right artist?")
        task.enqueue("Use the live version instead.")
        _ = task.update(updateTask("change", item: 1, event: 2))
        #expect(task.pending?.id == 1 && !task.complete)
        _ = task.update(updateTask("answer", item: 1, event: 1))
        #expect(task.events.first?.intent == .answer && task.pending?.id == 2)
        _ = task.update(updateTask("change", item: 1, event: 2))
        let revised = task
        _ = task.update(updateTask("plan", parts: ["Play", "in Spotify"]))
        #expect(task == revised && task.parts.first?.text.contains("live version") == true)
        #expect(task.open == [1] && task.parts.first?.evidence == nil)
        task.enqueue("Open the artist page too.")
        _ = task.update(updateTask("add", event: 3))
        _ = task.update(updateTask("add", event: 3))
        #expect(task.pending == nil && task.open == [1, 2] && task.events.last?.part == 2)
    }

    @Test func preflightCorrectionsSurvivePlanningAndKeepTheirTargets() throws {
        let original = "Find the team schedule and read the times."
        var task = TaskRecord(original)
        task.sawScreen()
        task.openingResult = "Switched to Calendar."
        let words = ["Use the blue schedule.", "Write a note.", "Include the room too."]
        task.enqueue(words[0])
        _ = task.update(updateTask("change", item: 1, event: 1))
        task.enqueue(words[1])
        _ = task.update(updateTask("add", event: 2))
        task.enqueue(words[2])
        _ = task.update(updateTask("change", item: 2, event: 3))
        let data = try JSONEncoder().encode(task)
        var restored = try JSONDecoder().decode(TaskRecord.self, from: data)
        let plan = updateTask("plan", parts: ["Find", "read", "Write"])
        _ = restored.update(plan)
        #expect(restored.nextPart == 1 && restored.open == [1, 2, 3])
        #expect(restored.parts.map(\.text).joined() == ([original] + words).joined(separator: "\n"))
        #expect(restored.events.map(\.intent) == [.change, .add, .change])
        #expect(restored.events.map(\.part) == [1, 3, 3])

        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "correctionsBeforeWork")
        let old = try JSONSerialization.data(withJSONObject: legacy)
        var prior = try JSONDecoder().decode(TaskRecord.self, from: old)
        let saved = prior
        _ = prior.update(plan)
        #expect(prior == saved)
    }

    @Test func singleSplitAdditionDoesNotSwallowAnUnplannedOriginal() {
        var task = TaskRecord("Find the route and check the time.")
        task.enqueue("Save the map and open the timetable.")
        _ = task.update(updateTask("add", event: 1, parts: ["Save", "open"]))
        #expect(task.parts.first?.text == task.original)
        _ = task.update(updateTask("plan", parts: ["Find", "check"]))
        #expect(task.parts.map(\.text) == ["Find the route and ", "check the time.", "Save the map and ", "open the timetable."])
        #expect(task.events.first?.part == 3)
    }

    @Test func captureLimitsSurviveResumeWithoutPersistingGrants() throws {
        var task = TaskRecord("Inspect the page and record a short clip.")
        let initial = try JSONEncoder().encode(task)
        task.cameraRequested = true
        task.clipRequested = true
        task.phase = .paused
        let saved = try JSONEncoder().encode(task)
        let restored = try JSONDecoder().decode(TaskRecord.self, from: saved)
        #expect(restored.resumable && restored.cameraRequested == true && restored.clipRequested == true)
        let old = try JSONDecoder().decode(TaskRecord.self, from: initial)
        #expect(old.cameraRequested == nil && old.clipRequested == nil)
    }

    @Test func splittingAnEarlyAdditionLeavesTheOriginalPlannable() throws {
        let request = "Find the route, check the time, then write a note."
        var task = TaskRecord(request)
        task.enqueue("Also 📌 save the map and open the timetable.")
        task.enqueue("Use the Saturday timetable.")
        _ = task.update(updateTask("add", event: 1, parts: ["save", "open"]))
        _ = task.update(updateTask("change", item: 3, event: 2))
        #expect(task.pending == nil && task.nextPart == 1)
        #expect(task.context.contains("use plan now"))
        let saved = try JSONEncoder().encode(task)
        for extra in [[], ["save", "open"]] {
            var restored = try JSONDecoder().decode(TaskRecord.self, from: saved)
            let plan = updateTask("plan", parts: ["Find", "check", "write"] + extra)
            _ = restored.update(plan)
            #expect(restored.open == [1, 2, 3, 4, 5])
            #expect(restored.parts.prefix(3).map(\.text).joined() == request)
            #expect(restored.parts.suffix(2).map(\.text) == task.parts.suffix(2).map(\.text))
            #expect(restored.events.map(\.part) == [4, 5])
            #expect(restored.orderProblem(for: 4) != nil)
            let planned = restored
            _ = restored.update(plan)
            #expect(restored == planned)
        }
        task.observe(item: 1, action: "click", receipt: "Verified: route visible")
        let started = task
        _ = task.update(updateTask("plan", parts: ["Find", "check", "write"]))
        #expect(task == started)
    }

    @Test func repeatedChangesCannotEraseTheFactThatWorkStarted() {
        var task = TaskRecord("Open the report and draft a reply.")
        task.sawScreen()
        task.observe(item: 1, action: "click", receipt: "Verified: report visible")
        for id in 1...2 {
            task.enqueue("Choose version \(id) instead.")
            _ = task.update(updateTask("change", item: 1, event: id))
        }
        let saved = task
        _ = task.update(updateTask("plan", parts: ["Open", "draft"]))
        #expect(task == saved && task.open == [1])
    }

    @Test func oneFailureCannotCloseAnAddedPartOrATimer() {
        for timer in [true, false] {
            var task = TaskRecord("Find the report.")
            if timer {
                _ = task.schedule("Check the queue.", deadline: .now + .seconds(30))
            } else {
                task.enqueue("Check the queue.")
                _ = task.update(updateTask("add", event: 1))
            }
            let before = task
            let closed = task.conclude(message: "No report.", incomplete: true)
            #expect(!closed && task == before && task.open == [1, 2])
            _ = task.update(updateTask("blocked", item: 1, evidence: "No report."))
            _ = task.update(updateTask("blocked", item: 2, evidence: "Queue unavailable."))
            let reported = task.conclude(message: "Neither was available.", incomplete: true)
            #expect(reported && task.blocked.count == 2)
        }
    }

    @Test func malformedStoredEventCannotMutateAnUnrelatedTaskPart() throws {
        var task = TaskRecord("Open a list")
        task.enqueue("Find its author")
        let data = try JSONEncoder().encode(task)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["events"] = [["id": 99, "words": "Find its author"]]
        let damaged = try JSONSerialization.data(withJSONObject: object)
        do {
            var decoded = try JSONDecoder().decode(TaskRecord.self, from: damaged)
            let prior = decoded
            _ = decoded.update(updateTask("add", event: 99))
            #expect(decoded == prior)
        } catch is DecodingError { /* Refusing the damaged record at load is also safe. */ }
    }

    @Test func followupPartsAndQueuedCorrectionPreserveThePriorReceipt() throws {
        var task = TaskRecord("Close the two tabs.")
        task.sawScreen()
        task.observe(item: 1, action: "press_keys", receipt: "Pressed cmd+w.")
        let prior = task.parts[0]
        let request = "Can you scroll down and take a screenshot of the image?"
        task.enqueue(request)
        task.enqueue("Scroll up.")
        let before = task
        _ = task.update(updateTask("change", item: 1, event: 2))
        _ = task.update(updateTask("add"))
        #expect(task == before)

        _ = task.update(updateTask("add", event: 1, parts: ["scroll down", "take a screenshot"]))
        #expect(task.parts.first == prior && task.open == [1, 2, 3])
        #expect(task.parts.dropFirst().map(\.text).joined() == request)
        #expect(task.pending?.id == 2 && task.events.first?.part == 2)
        let afterAdd = task
        _ = task.update(updateTask("add", event: 1))
        _ = task.update(updateTask("change", item: 2))
        _ = task.update(updateTask("change", item: 99, event: 2))
        #expect(task == afterAdd)

        _ = task.update(updateTask("change", item: 2, event: 2, parts: ["Scroll up."]))
        #expect(task.pending == nil && task.events.map(\.part) == [2, 2])
        #expect(task.parts.first == prior && task.parts.last == afterAdd.parts.last)
        let corrected = try #require(task.parts.first { $0.id == 2 })
        #expect(corrected.text.hasSuffix("Scroll up.") && corrected.observation == nil)
        _ = task.update(updateTask("done", item: 1, evidence: "Both tabs are gone."))
        #expect(task.nextPart == 2 && task.orderProblem(for: 3) != nil)
    }

    @Test func singleOrDefaultPartDoesNotTriggerAReplan() {
        let boundaries: [[String]?] = [nil, [], [""], ["", " "], ["Close both tabs"]]
        for starts in boundaries {
            var task = TaskRecord("Continue.")
            task.enqueue("Close the two tabs.")
            _ = task.update(updateTask("add", event: 7, parts: starts))
            #expect(task.pending?.id == 1)
            _ = task.update(updateTask("add", parts: starts))
            #expect(task.pending == nil && task.open == [1, 2])
            #expect(task.parts.last?.text == "Close the two tabs.")
        }
        var answer = TaskRecord("Write a note")
        answer.enqueue("Pears", question: "What goes on it?")
        _ = answer.update(updateTask("answer", parts: ["Pears"]))
        #expect(answer.pending == nil && answer.events.first?.intent == .answer && answer.open == [1])
    }

    @Test func badFollowupBoundariesCannotInventStepsOrLoseAnActiveRequest() {
        var task = TaskRecord("Read the news.")
        task.sawScreen()
        task.observe(item: 1, action: "wait", receipt: "Waited 1.9 s.")
        let prior = task.parts.first
        let request = "Take a screenshot and attach it to a draft. Do not send it."
        task.enqueue(request)
        _ = task.update(updateTask("add", event: 1, parts: ["Take a screenshot", "Send a message"]))
        #expect(task.pending == nil && task.events.first?.part == 2)
        #expect(task.parts.first == prior && task.parts.dropFirst().map(\.text) == [request])
    }

    @Test func multiStepChangeKeepsOtherIDsAndDeadlines() throws {
        var task = TaskRecord("Find the report and save a draft.")
        _ = task.update(updateTask("plan", parts: ["Find", "save"]))
        task.sawScreen()
        task.observe(item: 1, action: "click", receipt: "Verified: report open")
        _ = task.schedule("Check the export", deadline: .now + .seconds(60))
        let untouched = Array(task.parts.dropFirst())
        task.enqueue("Use the new report and check the units.")
        _ = task.update(updateTask("change", item: 1, event: 1, parts: ["Use", "check"]))
        #expect(task.pending == nil && task.events.first?.part == 1)
        #expect(task.parts.map(\.id) == [1, 4, 2, 3] && Array(task.parts.suffix(2)) == untouched)
        #expect(task.parts.first?.observation == nil && task.parts.first?.status == .todo)
        #expect(task.nextPart == 1 && task.orderProblem(for: 3) == nil)
        _ = task.update(updateTask("blocked", item: 3, evidence: "The export belongs to the replaced report."))
        _ = task.update(updateTask("done", item: 1, evidence: "New report visible."))
        #expect(task.nextPart == 4 && task.orderProblem(for: 2) != nil)
        let extra = try #require(task.parts.first { $0.id == 4 })
        #expect(extra.text == "check the units.")
    }

    @Test func aPauseStaysInHistoryWithoutBecomingPartOfTheResumedPlan() throws {
        let original = "Find the route and check the time."
        var task = TaskRecord(original)
        task.enqueue("Wait a minute.")
        task.enqueue("Write a note.")
        _ = task.update(updateTask("pause", event: 1))
        let saved = try JSONEncoder().encode(task)
        var resumed = try JSONDecoder().decode(TaskRecord.self, from: saved)
        #expect(resumed.phase == .paused && resumed.pending?.id == 2)
        let plan = updateTask("plan", parts: ["Find", "check"])
        let duringPause = resumed.acceptOriginalPlan(plan)
        #expect(duringPause == nil && resumed.open == [1])
        resumed.phase = .running
        _ = resumed.update(updateTask("add", event: 2))
        resumed.enqueue("Use the Saturday schedule.")
        _ = resumed.update(updateTask("change", item: 2, event: 3))
        _ = resumed.update(updateTask("plan", parts: ["Find", "check", "Write"]))
        #expect(resumed.open == [1, 2, 3] && resumed.nextPart == 1)
        #expect(resumed.events.map(\.intent) == [.pause, .add, .change])
        #expect(resumed.events.map(\.part) == [nil, 3, 3])
        #expect(resumed.parts.map(\.text).joined() == original + "\nWrite a note.\nUse the Saturday schedule.")
        var progress = TaskProgress(original)
        progress.task = resumed
        #expect(progress.changes == ["Write a note.", "Use the Saturday schedule."])
    }

    @Test func aResumedAnswerStillRequiresAnObservationAndHonoursRefusals() throws {
        var task = TaskRecord("What time is shown?")
        task.enqueue("Pause for now.")
        _ = task.update(updateTask("pause", event: 1))
        let saved = try JSONEncoder().encode(task)
        var resumed = try JSONDecoder().decode(TaskRecord.self, from: saved)
        var paused = resumed
        paused.sawScreen()
        let whilePaused = paused.conclude(message: "Noon", incomplete: false, answer: true)
        #expect(!whilePaused && !paused.complete)
        resumed.phase = .running
        let early = resumed.conclude(message: "Noon", incomplete: false, answer: true)
        #expect(!early && !resumed.complete)
        resumed.sawScreen()
        var refused = resumed
        refused.observe(item: 1, action: "click", receipt: "Not done: target changed.")
        refused.sawScreen()
        let claimed = refused.conclude(message: "Noon", incomplete: false, answer: true)
        #expect(!claimed && !refused.complete)
        let done = resumed.conclude(message: "Noon", incomplete: false, answer: true)
        #expect(done && resumed.complete && resumed.events.first?.intent == .pause)
    }

    @Test func aPauseIsNotAClarificationForTheCamera() {
        var progress = TaskProgress("Read the label.")
        progress.task.enqueue("The blue one.", question: "Which label?")
        _ = progress.task.update(updateTask("answer", event: 1))
        progress.task.enqueue("Hold on.", question: "Which side?")
        _ = progress.task.update(updateTask("pause", item: 1, event: 2))
        progress.task.phase = .running
        let goal = progress.cameraGoal(item: 1)
        #expect(goal.contains("The blue one.") && !goal.contains("Hold on."))
    }

    @Test func pausedRecordResumesAtItsPendingEventWithoutResettingTheClock() throws {
        let history = try taskFixture()
        defer { try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) }
        let store = TaskStore(besideHistory: history)
        var task = TaskRecord("Check the export")
        _ = task.schedule("Check results", deadline: .now + .seconds(300))
        task.enqueue("Pause")
        task.enqueue("Stop")
        _ = task.update(updateTask("pause", event: 1))
        try store.save(task)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let records = try store.read()
        var saved = try #require(records.first)
        #expect(saved.id == task.id && saved.phase == .paused && saved.resumable && saved.pending?.id == 2)
        #expect(saved.parts.last?.deadline == task.parts.last?.deadline)
        saved.phase = .running
        _ = saved.update(updateTask("stop", event: 2))
        #expect(saved.phase == .stopped && !saved.resumable)
        try store.save(saved)
        #expect(try store.read().map(\.id) == [task.id])
        #expect(History(file: history).clear())
        #expect(try store.read().isEmpty)
    }

    @Test func ownerMemoryIsPrivateBoundedAndRequiresFreshConsent() async throws {
        let history = try taskFixture()
        defer { try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) }
        let memory = OwnerMemory(besideHistory: history)
        let line = "Prefer short lists."
        for bad in ["", "Two\nlines", "Hidden\u{202E}text", String(repeating: "a", count: 161)] {
            _ = await memory.propose(bad) { _ in Issue.record("Invalid proposal reached review"); return false }
        }
        _ = await memory.propose(line) { _ in false }
        #expect(try memory.read().isEmpty)
        _ = await memory.propose(" \(line) ") { $0 == line }
        _ = await memory.propose(line) { _ in Issue.record("Duplicate asked again"); return false }
        #expect(try memory.read() == line)
        let attributes = try FileManager.default.attributesOfItem(atPath: memory.file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let edit = "Use numbered lists."
        _ = await memory.propose("Add headings.") { _ in
            do { try memory.edit(edit, replacing: line) } catch { Issue.record(error) }
            return true
        }
        #expect(try memory.read() == edit)
        let full = String(repeating: "x", count: OwnerMemory.limit)
        try memory.edit(full, replacing: edit)
        #expect(throws: CocoaError.self) { try memory.edit(full + "x", replacing: full) }
        _ = await memory.propose(line) { _ in Issue.record("Full memory requested approval"); return true }
        try memory.edit("", replacing: full)
        #expect(try memory.read().isEmpty)
        #expect(memory.context.isEmpty)
    }
}

extension AllChecks.ControlChecks {
    @Test func continuedDictationKeepsTheOrderAndEvidenceThroughResume() throws {
        var task = TaskRecord("Three things.")
        task.enqueue("Look up the bus and find the departure time.")
        task.enqueue("Then write it down.")
        _ = task.update(updateTask("answer", event: 1))
        let saved = task
        _ = task.update(updateTask("add", event: 2, parts: ["Look up", "invented"]))
        #expect(saved == task)
        let starts = ["Look up", "find", "write"]
        _ = task.update(updateTask("add", event: 2, parts: starts))
        #expect(task.open == [1, 2, 3] && task.nextPart == 1 && task.pending == nil)
        #expect(task.parts.map(\.text).joined() == "Three things.\nLook up the bus and find the departure time.\nThen write it down.")
        #expect(task.events.map(\.part) == [1, 2])
        task.sawScreen()
        _ = task.update(updateTask("done", item: 2, evidence: "Too early"))
        #expect(task.open == [1, 2, 3])
        task.observe(item: nil, action: "click", receipt: "Verified: schedule opened")
        #expect(task.parts[0].status == .doing && task.parts[1].status == .todo)
        let blanket = task.conclude(message: "No schedule", incomplete: true)
        #expect(!blanket && task.blocked.isEmpty)
        _ = task.update(updateTask("done", item: 1, evidence: "Route visible"))
        task.phase = .paused
        let file = try taskFixture()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = TaskStore(besideHistory: file)
        try store.save(task)
        let restored = try #require(try store.read().first)
        #expect(restored == task && restored.nextPart == 2 && restored.orderProblem(for: 3) != nil)
    }

    @Test func conversationContainsIndependentRunsAcrossMicAndModelChanges() throws {
        let file = try taskFixture()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = History(file: file, continuous: true)
        let a = TaskRecord("Three things."), b = TaskRecord("Also write them down.")
        let store = TaskStore(besideHistory: file)
        try store.save(a)
        try store.save(b)
        history.begin(a.original, model: "main")
        history.record(.run, a.id.uuidString)
        history.record(.question, "Which items?")
        history.record(.answer, "Apples and pears")
        let first = try #require(history.sections().first)
        #expect(history.rename(first, to: "Errands"))
        history.recordWithNextRequest(.note, "Microphone input interrupted. Reconnecting.")
        history.begin(b.original, model: "other")
        history.record(.run, b.id.uuidString)
        history.modelStep(driver: false, model: "other", source: "Local", detail: "Wrote list", seconds: 0.4)
        let joined = try #require(history.sections().first)
        #expect(history.sections().count == 1 && joined.chatTitle == "Errands")
        #expect(joined.runIDs == [a.id, b.id])
        let feed = ChatTranscript(joined)
        #expect(feed.items.filter { $0.kind == .owner }.map(\.text) == [a.original, "Apples and pears", b.original])
        #expect(feed.items.last?.step?.model == "other" && !feed.items.contains { $0.text.contains("Session: ") })
        history.endSession()
        history.begin("Resume", model: "other")
        history.record(.run, b.id.uuidString)
        #expect(history.sections().count == 2)
        #expect(history.delete(joined))
        #expect(try store.read().map(\.id) == [b.id])
        #expect(history.sections().first?.runIDs == [b.id])
        history.begin("Continue", model: "other")
        #expect(history.sections().count == 1)
    }
}

extension AllChecks.ControlChecks {
    @Test func delayedSpeechAfterAPauseIsStoredWithoutExecutingOrApproving() throws {
        let file = try taskFixture()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let f = ControlSelfTest.fixture(historyFile: file)
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        let store = TaskStore(besideHistory: file)
        var task = TaskRecord("Prepare a draft")
        task.phase = .paused
        try store.save(task)
        f.history.begin(task.original, model: "local")
        f.history.record(.run, task.id.uuidString)
        f.executor.dryRun = false
        #expect(!runner.savePausedCorrection("yes", taskID: UUID()))
        #expect(runner.savePausedCorrection("Use the later date.", taskID: task.id))
        let paused = try #require(try store.read().first)
        #expect(paused.pending?.words == "Use the later date." && paused.pending?.intent == nil)
        #expect(paused.phase == .paused && !runner.isRunning && runner.stepLog.read().isEmpty)
        task.phase = .stopped
        try store.save(task)
        #expect(!runner.savePausedCorrection("yes", taskID: task.id))
        #expect(try store.read() == [task])
    }
}
