import AppKit
import SwiftUI
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func orderedPartsAndActionPurposeStayWithTheirOwnRun() throws {
        let file = Project.scratch("chat-purpose").appending(path: "History.md")
        let history = History(file: file, continuous: true)
        defer { _ = history.clear() }
        let parts = ["Open the playlist", "play a song", "pause it", "tell me the title"]
        var record = TaskRecord(parts.joined(separator: " "))
        let receipt = record.update(.init(parts: parts, operation: "plan"))
        #expect(receipt == "Recorded 4 ordered parts.")
        record.phase = .finished
        try TaskStore(besideHistory: file).save(record)
        history.begin(record.original, model: "Main")
        history.record(.run, record.id.uuidString)
        func log(_ detail: String, tool: String = "update_task", parts: [String]? = nil, purpose: String? = nil) {
            history.modelStep(driver: false, model: "Main", source: "Local", detail: detail,
                              seconds: 0.1, tool: tool, parts: parts, purpose: purpose)
        }
        log(receipt)
        log("Part 2 is doing.")
        log("Screen location", tool: "click")
        log("Part 2 is done.")
        log("Screen location", tool: "drag")
        history.record(.run, UUID().uuidString)
        log(receipt)
        log("Part 2 is doing.")
        log("Screen location", tool: "click")
        history.record(.run, UUID().uuidString)
        log(receipt, parts: parts)
        log("Part 2 is doing.")
        log("Screen location", tool: "click", purpose: "Start playback")
        log("Keyboard input", tool: "press_keys", purpose: "Pause playback")
        let chat = try #require(history.sections().first)
        let items = ChatTranscript(chat).items
        #expect(items.filter { $0.text == receipt }.map(\.parts) == [parts, [], parts])
        #expect(items.compactMap(\.taskContext) == ["For part 2 · play a song"])
        #expect(items.filter { $0.summary == "Purpose wasn’t recorded" }.count == 3)
        #expect(items.compactMap { $0.step?.purpose } == ["Start playback", "Pause playback"])
        #expect(chat.matches("Pause playback"))
        #expect(items.last?.matches("Pause playback") == true)
    }

    @MainActor private func activityChat() throws -> (History, History.Section) {
        let file = Project.scratch("chat-activity").appending(path: "History.md")
        let history = History(file: file)
        history.begin("Open the calendar and check Thursday.", model: "Main / 35B")
        history.modelStep(driver: false, model: "Main / 35B", source: "LM Studio",
                          detail: "Chose Calendar", seconds: 1.425)
        history.record(.note, "model answered in 1.4 s")
        history.record(.action, "open_app · Calendar · attempted")
        history.modelStep(driver: false, model: "Main / 35B", source: "LM Studio",
                          detail: "Opened Calendar", seconds: 0.24, tool: "open_app")
        history.modelStep(driver: true, model: "Fast · 2B", source: "LM Studio",
                          detail: "Found the Today button", seconds: 0.35)
        history.modelStep(driver: true, model: "Fast · 2B", source: "LM Studio",
                          detail: "Selected Today", seconds: 0.043, tool: "click")
        history.record(.question, "Should I check the whole day?")
        history.record(.answer, "Just the afternoon.")
        history.record(.request, "added while working: Check Friday instead.")
        history.modelStep(driver: false, model: "Main / 35B", source: "LM Studio",
                          detail: "Resumed after driver · Checked Friday", seconds: 1.02)
        history.record(.reply, "Friday has two meetings.")
        let chat = try #require(History(file: file).sections().first)
        return (history, chat)
    }

    @Test func modelActivityKeepsHandoffsToolTimesAndCorrections() throws {
        let (history, chat) = try activityChat()
        defer { _ = history.clear() }
        let transcript = ChatTranscript(chat)
        #expect(transcript.requests == 3 && transcript.tools == 2)
        #expect(transcript.items.map(\.kind) == [
            .owner, .turn, .action, .turn, .action, .question, .owner, .owner, .turn, .reply
        ])
        let steps = chat.entries.compactMap(\.modelStep)
        #expect(steps.map(\.operation) == ["Model request", "Open app", "Model request", "Click", "Model request"])
        #expect(steps.map(\.seconds) == [1.425, 0.24, 0.35, 0.043, 1.02])
        #expect(steps.compactMap(\.tool) == ["open_app", "click"])
        #expect(steps.compactMap(\.duration).contains("43 ms"))
        #expect(transcript.items.compactMap(\.step) == steps)
        #expect(transcript.items.filter { $0.step != nil }.map(\.icon) ==
                ["brain", "macwindow", "brain", "cursorarrow.click", "brain"])
        #expect(transcript.items[4].key == "Click" && transcript.items[4].step?.duration == "43 ms")
        #expect(transcript.items.filter { $0.kind == .owner }.map(\.text).suffix(2) == ["Just the afternoon.", "Check Friday instead."])
        #expect(history.rename(chat, to: "End of week"))
        #expect(history.sections().first?.entries.compactMap(\.modelStep) == steps)
    }

    @Test func modelActivitySearchesEachModelWithoutInventingLegacySteps() throws {
        let (history, chat) = try activityChat()
        defer { _ = history.clear() }
        let old = History.Section(id: 99, title: "2025-01-01 10:00 · Previous",
                                  lines: ["10:00:00 request: Hello", "10:00:01 note: Driver handled a click",
                                          "10:00:02 model: invalid data", "10:00:03 reply: Hello there"])
        let legacy = ChatTranscript(old)
        #expect(legacy.requests == 0 && legacy.tools == 0 && legacy.items.map(\.kind) == [.owner, .status, .reply])
        let index = ChatIndex([chat, old], query: "open app", order: .model)
        #expect(Set(chat.recordedModels) == ["Main / 35B", "Fast · 2B"])
        #expect(index.first == chat.id && index.groups.first?.id == "Main / 35B")
        #expect(chat.matches("fast · 2b") && chat.matches("LM Studio") && chat.matches("open_app"))
        #expect(ChatIndex([chat, old], query: "Checked Friday", order: .recent).first == chat.id)
        #expect(ChatIndex([chat, old], query: "Previous", order: .recent).first == old.id)
        history.modelStep(driver: true, model: "Fast · 2B", source: "LM Studio",
                          detail: "Deferred\n## Not a new heading", seconds: .nan)
        let saved = history.sections()
        #expect(saved.count == 1)
        let last = try #require(saved.first?.entries.last?.modelStep)
        #expect(last.seconds == nil && last.detail == "Deferred ## Not a new heading")
    }

    @Test func legacyOwnerAnswerRequiresUniqueMatchingRunAndQuestion() throws {
        let prompt = "Which day?"
        let request = "Look up the next meeting."
        var task = TaskRecord(request)
        task.model = "Fixture"
        task.enqueue("Friday", question: prompt)
        var chat = History.Section(id: 2, title: "2026-03-07 10:00 · Fixture", lines: [
            "10:00:02 request: " + request,
            "10:00:08 note: the model asked: Which day? -> answered (6 characters)"
        ])
        let start = try #require(chat.date)
        let record = StepRecord(time: start.addingTimeInterval(3), task: task.id.uuidString, step: 1,
                                model: task.model, provider: "local", looking: 0.2, firstByte: 0.1, callParsed: 1,
                                replyEnded: 5, actionPosted: nil, screenSettled: 5.5, acting: 4, pictureBytes: 1)
        chat = History.Section(id: chat.id, title: chat.title, lines: chat.lines + ["10:00:09 note: " + record.historyLine])
        #expect(ChatTranscript(chat).items.last?.text.contains("6 characters") == true)
        #expect(History.recover(chat, records: [task], steps: []).isEmpty)
        #expect(History.recover(chat, records: [task], steps: [record, record]).isEmpty)
        var other = task
        other.id = UUID()
        #expect(History.recover(chat, records: [other], steps: [record]).isEmpty)
        chat.legacyAnswers = History.recover(chat, records: [task], steps: [record])
        #expect(ChatTranscript(chat).items.map(\.text) == [request, prompt, "Friday"])
        task.enqueue("Monday", question: prompt)
        #expect(History.recover(chat, records: [task], steps: [record]).isEmpty)
    }

    @Test func oneStreamPreservesMidnightAndHidesPrivateInput() {
        let old = History.Section(id: 1, title: "2026-03-07 00:00 · Fixture", lines: [
            "00:00:01 request: Find the report",
            "23:59:59 note: microphone: echo cancellation on (1 ch, 48000 Hz)",
            "00:00:02 note: told the model: Since your last picture the owner clicked at (23, 99) and pressed keys.",
            "00:00:02 action: type_text · PRIVATE · verified",
            "00:00:02 approval: sending · declined by voice",
            "00:00:03 note: Stopped. Any model request in flight was cancelled."
        ])
        let stream = ChatTranscript(old).items
        #expect(stream.map(\.kind) == [.mic, .owner, .input, .action, .declined, .stopped])
        #expect(stream.map(\.day) == [-1, 0, 0, 0, 0, 0])
        #expect(stream[2].text == "Clicked · Pressed keys")
        #expect(!stream.contains { $0.text.contains("PRIVATE") || $0.text.contains("23, 99") })
        let later = History.Section(id: 2, title: "", lines: [
            "23:59:58 request: Pick a day", "23:59:59 question: Which day?", "00:00:00 answer: Tuesday",
            "00:00:01 skipped: Missing access", "00:00:02 outcome: Calendar was left unchanged."
        ])
        #expect(ChatTranscript(later).items.map(\.day) == [0, 0, 1, 1, 1])
    }

    @Test func chatTaskControlsAppearOnceAndPreviewUsesTheLastRun() throws {
        var task = TaskRecord("Check the calendar.")
        task.phase = .paused
        var orphan = TaskRecord("An older request with no run link.")
        orphan.phase = .paused
        let older = History.Section(id: 2, title: "2026-03-07 10:00 · Main", lines: [
            "10:00:00 request: Check the calendar.", "10:00:00 run: " + task.id.uuidString,
            "10:00:01 outcome: Task paused"
        ])
        let session = History.Section(id: 3, title: "2026-03-07 11:00 · Main", lines: [
            "11:00:00 request: Check the week.", "11:00:00 run: " + UUID().uuidString,
            "11:00:02 reply: Finished earlier work.", "11:00:03 request: Check the calendar.",
            "11:00:03 run: " + task.id.uuidString, "11:00:05 question: Which day?", "11:00:06 outcome: Task paused"
        ])
        let index = ChatIndex([session, older], query: "", order: .oldest, tasks: [task, orphan])
        let rows = index.groups.flatMap(\.rows)
        #expect(rows.flatMap(\.tasks).map(\.id) == [task.id])
        #expect(rows.last?.preview == "Which day?" && index.unlinked.map(\.id) == [orphan.id])
        let failure = History.Section(id: 4, title: session.title, lines: session.lines + ["11:00:07 problem: Access denied."])
        #expect(ChatIndex([failure], query: "", order: .recent).groups.first?.rows.first?.preview == "Access denied.")
        let filtered = ChatIndex([session, older], query: "Which day", order: .title, tasks: [task, orphan])
        #expect(filtered.unlinked.isEmpty && filtered.first == session.id)
    }

}
