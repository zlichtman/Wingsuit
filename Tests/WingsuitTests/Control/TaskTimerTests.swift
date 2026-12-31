import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func timedPartsStayWithTheirOwnerRequestThroughCorrectionsAndRestart() throws {
        var task = TaskRecord("Play the selected song, then list its credits.")
        _ = task.update(.init(parts: ["Play", "then list"], operation: "plan"))
        task.sawScreen()
        _ = task.schedule("Pause the track", deadline: .now + .seconds(60), item: 1)
        let due = try #require(task.parts.last?.deadline)
        _ = task.schedule("Pause the track", deadline: .now + .seconds(300), item: 3)
        #expect(task.parts.count == 3 && task.parts.last?.deadline == due)
        task.enqueue("Check which track is playing first.")
        _ = task.update(.init(item: 3, operation: "change", event: 1))
        task = try JSONDecoder().decode(TaskRecord.self, from: JSONEncoder().encode(task))
        #expect(task.parts.last?.sourcePart == 1 && task.parts.last?.deadline == due)
        #expect(task.context.contains("Timed part 3 for part 1") && task.context.contains("planner reminder"))
        _ = task.update(.init(item: 1, operation: "done", evidence: "Song began playing."))
        _ = task.update(.init(item: 3, operation: "done", evidence: "Too early."))
        #expect(task.open == [1, 2, 3] && task.orderProblem(for: 3) == nil)
        _ = task.update(.init(item: 3, operation: "blocked", evidence: "The player switched to another song."))
        _ = task.update(.init(item: 1, operation: "blocked", evidence: "The requested playback was interrupted."))
        #expect(task.nextPart == 2 && task.open == [2])
    }

    @Test func identicalTimerLabelsDoNotMergeAcrossParts() throws {
        var task = TaskRecord("Check the first export.")
        task.enqueue("Check the other export too.")
        _ = task.update(.init(operation: "add", event: 1))
        task.sawScreen()
        _ = task.schedule("Inspect output", deadline: .now - .seconds(1), item: 1)
        _ = task.schedule("Inspect output", deadline: .now + .seconds(90), item: 2)
        #expect(task.parts.suffix(2).compactMap(\.sourcePart) == [1, 2])
        _ = task.update(.init(item: 1, operation: "done", evidence: "Export started."))
        #expect(task.open == [1, 2, 3, 4])
        _ = task.update(.init(item: 3, operation: "done", evidence: "First file visible."))
        _ = task.update(.init(item: 1, operation: "done", evidence: "First file opened."))
        #expect(task.open == [2, 4])
        _ = task.schedule("Inspect output", deadline: .now + .seconds(120), item: 1)
        #expect(task.parts.count == 4 && task.parts.last?.sourcePart == 2)
    }

    @Test func retryingATimedPartUsesItsOwnDeadlineAndParent() {
        var task = TaskRecord("Check the first export.")
        task.enqueue("Check the second export.")
        _ = task.update(.init(operation: "add", event: 1))
        _ = task.schedule("Inspect output", deadline: .now + .seconds(60), item: 1)
        let due = task.schedule("Inspect output", deadline: .now + .seconds(300), item: 2)
        let before = task
        let retry = task.schedule("Inspect output", deadline: .now + .seconds(600), item: 4)
        #expect(task == before)
        #expect(abs((retry - due).seconds) < 1)
        _ = task.schedule("Check the second file size", deadline: .now + .seconds(90), item: 4)
        #expect(task.parts.last?.sourcePart == 2 && task.parts.count == 5)
    }

    @Test func retryingACorrectedReminderAfterResumeKeepsOneClock() throws {
        var task = TaskRecord("Check the export.")
        let due = task.schedule("Inspect output", deadline: .now + .seconds(60), item: 1)
        for words in ["Check the final version.", "Look in Downloads."] {
            task.enqueue(words)
            _ = task.update(.init(item: 2, operation: "change", event: task.events.count))
        }
        task.phase = .paused
        var resumed = try JSONDecoder().decode(TaskRecord.self, from: JSONEncoder().encode(task))
        resumed.phase = .running
        let before = resumed
        let retry = resumed.schedule("Inspect output", deadline: .now + .seconds(300), item: 1)
        #expect(resumed == before && resumed.open == [1, 2])
        #expect(abs((retry - due).seconds) < 1)
        #expect(resumed.parts.last?.text.hasSuffix("Look in Downloads.") == true)
        _ = resumed.update(.init(item: 2, operation: "blocked", evidence: "The export was cancelled."))
        _ = resumed.schedule("Inspect output", deadline: .now + .seconds(90), item: 1)
        #expect(resumed.open == [1, 3] && resumed.parts.last?.sourcePart == 1)
    }

    @Test func aLegacyReminderDoesNotLeaveANewFollowUpWithoutAParent() throws {
        var task = TaskRecord("Check the export.")
        _ = task.schedule("Inspect output", deadline: .now + .seconds(60), item: 1)
        let data = try JSONEncoder().encode(task)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var parts = try #require(legacy["parts"] as? [[String: Any]])
        parts[1].removeValue(forKey: "sourcePart")
        legacy["parts"] = parts
        var restored = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        let before = restored
        _ = restored.schedule("Inspect output", deadline: .now + .seconds(300), item: 2)
        #expect(restored == before)
        _ = restored.schedule("Check file size", deadline: .now + .seconds(90), item: 2)
        #expect(restored.parts.last?.sourcePart == 1 && restored.parts.count == 3)
        restored.sawScreen()
        _ = restored.update(.init(item: 1, operation: "done", evidence: "Export complete."))
        #expect(restored.open == [1, 2, 3])
    }
}
