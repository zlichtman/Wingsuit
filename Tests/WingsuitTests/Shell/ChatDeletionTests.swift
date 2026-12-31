import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ShellChecks {
    private func chatStep(_ id: UUID) -> StepRecord {
        StepRecord(time: Date(), task: id.uuidString, step: 1, model: "Fixture", provider: "offline",
                   looking: 0, firstByte: nil, callParsed: nil, replyEnded: 1, actionPosted: nil,
                   screenSettled: nil, acting: 0, pictureBytes: 0)
    }

    @Test func deletingOneChatPreservesEqualRequestsAndOtherPrivateFiles() throws {
        let folder = Project.scratch("single-chat")
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = History(file: folder.appending(path: "history.md"))
        let tasks = TaskStore(besideHistory: history.file)
        let steps = StepLog(besideHistory: history.file)
        let memory = OwnerMemory(besideHistory: history.file)
        try memory.edit("Keep this preference", replacing: "")
        var first = TaskRecord("Same question")
        first.phase = .paused
        let second = TaskRecord(first.original)
        let seen = try ControlSelfTest.grey()
        var recordings: [URL] = []
        for record in [first, second] {
            history.begin(record.original, model: "Fixture")
            history.record(.run, record.id.uuidString)
            history.modelStep(driver: false, model: "Fixture", source: "Local", detail: "Thinking", seconds: 1)
            try tasks.save(record)
            steps.append(chatStep(record.id))
            let consent = RecordingConsent()
            consent.armed = true
            let model = ModelChoice(provider: .local, baseURL: "offline:", model: "Fixture", source: "Fixture")
            let recording = try #require(TaskRecording.start(besideHistory: history.file, request: record.original,
                                                             choice: model, consent: consent))
            recording.step(seen: seen, marks: [], model: "Fixture", driver: false)
            recording.finish(problem: nil, task: record)
            recordings.append(recording.folder)
        }
        let keep = recordings[0].appending(path: "step-777.jpg")
        try Data("owner file".utf8).write(to: keep)
        let extra = Data("not a step\n".utf8)
        PrivateLog.append(extra, to: steps.file)
        let original = try #require(history.sections().last)
        #expect(history.rename(original, to: "Renamed"))
        #expect(!history.delete(original))
        #expect(try tasks.read().count == 2 && steps.read().count == 2)
        let renamed = try #require(history.sections().last)
        #expect(history.delete(renamed))
        #expect(history.sections().count == 1)
        #expect(history.sections().first?.runID == second.id)
        #expect(history.sections().first?.entries.compactMap(\.modelStep).count == 1)
        #expect(try tasks.read() == [second])
        #expect(steps.read().map(\.task) == [second.id.uuidString])
        #expect(try Data(contentsOf: steps.file).suffix(extra.count) == extra)
        #expect(try memory.read() == "Keep this preference")
        #expect(try Data(contentsOf: keep) == Data("owner file".utf8))
        for filename in ["task.json", "step-1.jpg"] {
            #expect(!FileManager.default.fileExists(atPath: recordings[0].appending(path: filename).path))
            #expect(FileManager.default.fileExists(atPath: recordings[1].appending(path: filename).path))
        }
        #expect(!history.delete(renamed))
        for url in [history.file, tasks.file, steps.file] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test func sharedTaskSurvivesUntilLastRunAndLegacyTitlesNeverAuthorizeDeletion() throws {
        let folder = Project.scratch("shared-chat")
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = History(file: folder.appending(path: "history.md"))
        let tasks = TaskStore(besideHistory: history.file)
        let steps = StepLog(besideHistory: history.file)
        var task = TaskRecord("Repeat")
        task.phase = .paused
        try tasks.save(task)
        steps.append(chatStep(task.id))
        history.begin(task.original, model: "Fixture")
        history.record(.note, "run: " + task.id.uuidString)
        for detail in ["Initial", "Resumed"] {
            history.begin(task.original, model: "Fixture")
            history.record(.run, task.id.uuidString)
            history.record(.note, detail)
        }
        let legacy = try #require(history.sections().last)
        #expect(history.delete(legacy))
        let initial = try #require(history.sections().last)
        #expect(history.delete(initial))
        #expect(history.sections().count == 1)
        #expect(history.sections().first?.lines.last?.hasSuffix("Resumed") == true)
        #expect(try tasks.read() == [task])
        #expect(steps.read().count == 1)
        let resumed = try #require(history.sections().first)
        #expect(history.delete(resumed))
        #expect(history.sections().isEmpty)
        #expect(try tasks.read().isEmpty)
        #expect(steps.read().isEmpty)
    }

    @Test func staleChatAndCorruptTaskFileDoNotPartiallyDeleteData() throws {
        let folder = Project.scratch("private-chat")
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = History(file: folder.appending(path: "history.md"))
        let task = TaskRecord("Question")
        history.begin(task.original, model: "Fixture")
        history.record(.run, task.id.uuidString)
        let stale = try #require(history.sections().first)
        history.record(.reply, "New content")
        #expect(!history.delete(stale))
        let current = try #require(history.sections().first)
        let taskFile = TaskStore(besideHistory: history.file).file
        let damaged = Data("not JSON".utf8)
        try damaged.write(to: taskFile)
        let steps = StepLog(besideHistory: history.file)
        steps.append(chatStep(task.id))
        #expect(!history.delete(current))
        #expect(history.sections().first == current)
        #expect(try Data(contentsOf: taskFile) == damaged)
        #expect(steps.read().count == 1)
    }
}
