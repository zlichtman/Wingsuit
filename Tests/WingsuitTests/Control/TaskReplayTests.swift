import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    /// Frames are built in memory. No desktop, application, camera or model.
    private func replayFixture(_ step: Int) throws -> Sighting {
        let image = try #require(CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        image.setFillColor(CGColor(gray: step == 1 ? 0.2 : 0.8, alpha: 1))
        image.fill(frame)
        let pixels = try #require(image.makeImage())
        let data = try #require(NSBitmapImageRep(cgImage: pixels).representation(using: .jpeg, properties: [:]))
        return Sighting(displayID: 0, frame: frame, scale: 1, image: pixels, jpeg: data, capturedAt: .now)
    }

    private func recordedFixture(_ history: URL, changed: Bool = false) throws -> TaskReplay {
        let consent = RecordingConsent()
        let choice = ModelChoice(provider: .local, baseURL: "offline:", model: "Test", source: "Fixture")
        let request = "Open the list"
        #expect(TaskRecording.start(besideHistory: history, request: request, choice: choice, consent: consent) == nil)
        #expect(!FileManager.default.fileExists(atPath: TaskRecording.root(besideHistory: history).path))
        consent.armed = true
        let recording = try #require(TaskRecording.start(besideHistory: history, request: request, choice: choice, consent: consent))
        #expect(!consent.armed)
        let control = Executor.Mark(role: "button", label: "List", center: CGPoint(x: 30, y: 40), area: .toolbar)
        let calls = [
            ToolCall(id: "first", name: "click", arguments: Data(#"{"x":30,"y":40}"#.utf8)),
            ToolCall(id: "second", name: "done", arguments: Data(#"{"message":"The list is open.","result":"navigation","evidence":"List title visible"}"#.utf8))
        ]
        for (i, call) in calls.enumerated() {
            recording.step(seen: try replayFixture(i + 1), marks: [control], model: choice.model, driver: false)
            recording.model(seconds: 0.7, detail: "Chose next step")
            if i == 0 { recording.gate(.init(.click, target: changed ? .purchase : .navigation), .allow) }
            let receipt = ToolResult(id: call.id, name: call.name, text: i == 0 ? "Clicked List." : "Finished.")
            recording.tool(call, result: receipt, seconds: 0.2, interrupted: false)
            recording.reply(.init(text: "", calls: [call], anthropicContent: nil))
        }
        recording.finish(problem: nil)
        return try TaskReplay(folder: recording.folder)
    }

    @Test func taskReplayIsPrivateSingleUseAndIndependentOfRunnerSuccess() async throws {
        let root = Project.scratch("task-replay")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appending(path: "history.md")
        let replay = try recordedFixture(history)
        let file = replay.folder.appending(path: "task.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(replay.trace.steps.first?.controls.first?.mark.area == .toolbar)
        #expect(!replay.review.complete)
        let unscored = try await replay.run()
        #expect(unscored.matched && unscored.tools == 2 && unscored.modelSteps == 2)
        #expect(unscored.score.verifiedCompletion == nil && unscored.score.falseDone == nil)
        let rating = TaskReview(verifiedCompletion: false, wrongTurns: [1], unneededAsks: [],
                                falseDone: true, evidence: "The requested list is absent from the second frame.")
        try replay.save(rating)
        let reopened = try TaskReplay(folder: replay.folder)
        let report = try await reopened.run()
        #expect(report.score == rating && report.matched)
        let extra = replay.folder.appending(path: "owner-notes.txt")
        try Data("Keep".utf8).write(to: extra)
        #expect(TaskRecording.clear(besideHistory: history))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: extra.path))
    }

    @Test func taskReplayCatchesChangedPolicyWithoutAssumingConsent() async throws {
        let root = Project.scratch("task-replay-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let replay = try recordedFixture(root.appending(path: "history.md"), changed: true)
        let report = try await replay.run()
        #expect(!report.matched && report.changedGates == 1)
        #expect(report.differences >= 1 && !report.score.complete)
        #expect(throws: TaskReplay.Problem.review) { try replay.save(TaskReview()) }
        let file = replay.folder.appending(path: "step-1.jpg")
        try Data([1, 2, 3]).write(to: file)
        #expect(throws: TaskReplay.Problem.picture) { try replay.picture(replay.trace.steps[0]) }
    }

    @Test func taskReplayRestoresThePausedTaskAndRecordsAnOwnerPause() async throws {
        let root = Project.scratch("replay-paused")
        defer { try? FileManager.default.removeItem(at: root) }
        let consent = RecordingConsent()
        consent.armed = true
        var saved = TaskRecord("Inspect the list")
        saved.sawScreen()
        saved.observe(item: 1, action: "click", receipt: "Clicked.")
        saved.phase = .paused
        let choice = ModelChoice(provider: .local, baseURL: "offline:", model: "Fixture", source: "Tests")
        let recording = try #require(TaskRecording.start(besideHistory: root.appending(path: "test.md"),
                                                        request: saved.original, choice: choice, consent: consent))
        recording.resume(saved)
        recording.step(seen: try replayFixture(1), marks: [], model: choice.model, driver: false)
        recording.stopped()
        recording.finish(problem: nil, task: saved)
        let replay = try TaskReplay(folder: recording.folder)
        #expect(replay.trace.resumed?.parts.first?.status == .doing)
        let result = try await replay.run()
        #expect(result.matched && result.tools == 0 && !result.score.complete)
    }

    @Test func taskReplayKeepsCorrectionsAfterTheirActionAcrossContextRestarts() async throws {
        let root = Project.scratch("replay-updates")
        defer { try? FileManager.default.removeItem(at: root) }
        let consent = RecordingConsent()
        consent.armed = true
        let choice = ModelChoice(provider: .local, baseURL: "offline:", model: "Fixture", source: "Tests")
        let recording = try #require(TaskRecording.start(besideHistory: root.appending(path: "test.md"),
                                                        request: "Check the list", choice: choice, consent: consent))
        let click = ToolCall(id: "one", name: "click", arguments: Data(#"{"x":20,"y":40}"#.utf8))
        recording.step(seen: try replayFixture(1), marks: [], model: choice.model, driver: false)
        recording.correction("Check the title only", afterAction: true)
        recording.tool(click, result: ToolResult(id: "one", name: "click", text: "Clicked."),
                       seconds: 0.12, interrupted: false)
        recording.reply(.init(text: "", calls: [click], anthropicContent: nil))
        recording.verification(model: "Verifier", seconds: 0.3, detail: "Verified navigation")
        recording.step(seen: try replayFixture(2), marks: [], model: choice.model, driver: false)
        recording.contextRestart()
        recording.step(seen: try replayFixture(3), marks: [], model: choice.model, driver: false)
        let calls = [
            ToolCall(id: "two", name: "update_task", arguments: Data(#"{"operation":"change","event":1,"item":1}"#.utf8)),
            ToolCall(id: "three", name: "update_task", arguments: Data(#"{"operation":"done","item":1,"evidence":"List title visible"}"#.utf8)),
            ToolCall(id: "four", name: "done", arguments: Data(#"{"message":"The title is visible."}"#.utf8))
        ]
        for call in calls {
            recording.tool(call, result: ToolResult(id: call.id, name: call.name, text: "Finished."),
                           seconds: 0.1, interrupted: false)
        }
        recording.reply(.init(text: "", calls: calls, anthropicContent: nil))
        recording.finish(problem: nil)
        let replay = try TaskReplay(folder: recording.folder)
        #expect(replay.trace.steps[0].verification?.model == "Verifier")
        let result = try await replay.run()
        #expect(result.matched && result.tools == 4 && result.modelSteps == 3)
    }

    @Test func taskReplayKeepsOwnerInputWhenDriverYieldsWithoutActing() async throws {
        let root = Project.scratch("replay-driver-yield")
        defer { try? FileManager.default.removeItem(at: root) }
        let consent = RecordingConsent()
        consent.armed = true
        let choice = ModelChoice(provider: .local, baseURL: "offline:", model: "Planner", source: "Tests")
        let recording = try #require(TaskRecording.start(besideHistory: root.appending(path: "test.md"),
                                                        request: "Open the list", choice: choice, consent: consent))
        recording.step(seen: try replayFixture(1), marks: [], model: "Driver", driver: true)
        recording.correction("Read the title instead")
        recording.model(seconds: 0.05, detail: "Interrupted by owner update")
        recording.step(seen: try replayFixture(2), marks: [], model: choice.model, driver: false)
        let calls = [
            ToolCall(id: "a", name: "update_task", arguments: Data(#"{"operation":"change","event":1,"item":1}"#.utf8)),
            ToolCall(id: "b", name: "update_task", arguments: Data(#"{"operation":"done","item":1,"evidence":"Title reads List"}"#.utf8)),
            ToolCall(id: "c", name: "done", arguments: Data(#"{"message":"List"}"#.utf8))
        ]
        for call in calls {
            recording.tool(call, result: ToolResult(id: call.id, name: call.name, text: "Finished."),
                           seconds: 0.01, interrupted: false)
        }
        recording.reply(.init(text: "", calls: calls, anthropicContent: nil))
        recording.finish(problem: nil)
        let result = try await TaskReplay(folder: recording.folder).run()
        #expect(result.matched && result.modelSteps == 2 && result.tools == 3)
    }

}

extension AllChecks.ControlChecks {
    @Test func taskReplayPreservesASetupLaunchAndAnUpdateDuringReview() async throws {
        let root = Project.scratch("replay-setup")
        defer { try? FileManager.default.removeItem(at: root) }
        let consent = RecordingConsent()
        consent.armed = true
        let choice = ModelChoice(provider: .local, baseURL: "offline:", model: "Planner", source: "Tests")
        let recording = try #require(TaskRecording.start(besideHistory: root.appending(path: "history.md"),
                request: "Open Calendar and check the date. Then check the room.", choice: choice, consent: consent))
        func reply(_ tools: [(String, String)]) {
            let calls = tools.enumerated().map { index, tool in
                ToolCall(id: "call-\(index)", name: tool.0, arguments: Data(tool.1.utf8))
            }
            for call in calls {
                recording.tool(call, result: ToolResult(id: call.id, name: call.name, text: "Finished."),
                               seconds: 0.1, interrupted: false)
            }
            recording.reply(.init(text: "", calls: calls, anthropicContent: nil))
        }
        recording.step(seen: try replayFixture(1), marks: [], model: "Driver", driver: true, preparatoryLaunch: true)
        recording.correction("Use tomorrow's schedule.", afterAction: true)
        reply([("open_app", #"{"name":"Calendar"}"#)])
        recording.step(seen: try replayFixture(2), marks: [], model: "Driver", driver: true, reviewedEvent: 1)
        recording.correction("Also check availability.")
        reply([("update_task", #"{"operation":"change","event":1,"item":1}"#)])
        recording.step(seen: try replayFixture(3), marks: [], model: choice.model, driver: false)
        reply([
            ("update_task", #"{"operation":"add","event":2}"#),
            ("update_task", #"{"operation":"plan","parts":["Open Calendar","Then check","Also check"]}"#),
            ("update_task", #"{"operation":"done","item":1,"evidence":"Tomorrow is selected."}"#),
            ("update_task", #"{"operation":"done","item":2,"evidence":"Room 1."}"#),
            ("update_task", #"{"operation":"done","item":3,"evidence":"The room is free."}"#),
            ("done", #"{"message":"Room 1 is free tomorrow."}"#)
        ])
        recording.finish(problem: nil)
        let result = try await TaskReplay(folder: recording.folder).run()
        #expect(result.matched && result.modelSteps == 3 && result.tools == 8)
    }
}
