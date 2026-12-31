import AppKit
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func failedHistoryReadKeepsTheLastLoadedChat() throws {
        let suite = "Wingsuit.HistoryRead.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let settings = SettingsModel(defaults: defaults)
        let file = Project.scratch("history-read").appending(path: "History.md")
        let history = History(file: file)
        settings.refreshChats(from: history)
        #expect(settings.historyProblem == nil && settings.sections.isEmpty)
        history.begin("Keep this conversation", model: "Fixture")
        settings.refreshChats(from: history)
        let chat = try #require(settings.sections.first)
        settings.selectedChatID = chat.id
        let original = try Data(contentsOf: file)
        for invalid in [Data([0xFF]), Data("unexpected format".utf8)] {
            try invalid.write(to: file)
            settings.refreshChats(from: history)
            #expect(settings.historyProblem != nil && settings.selectedChat == chat)
            #expect(try Data(contentsOf: file) == invalid)
        }
        try original.write(to: file)
        settings.refreshChats(from: history)
        #expect(settings.historyProblem == nil && settings.selectedChat == chat)
    }

    @Test func newChatDoesNotDeleteHistoryOrInstructions() throws {
        let suite = "Wingsuit.ChatFixture.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        defaults.set("Keep replies short.", forKey: "customInstructions")
        let settings = SettingsModel(defaults: defaults)
        let file = Project.scratch("chat-fixture").appending(path: "conversation.md")
        let history = History(file: file)
        history.begin("First question", model: "Model A")
        history.record(.reply, "Answer A")
        history.begin("Another question", model: "Model B")
        settings.sections = history.sections()
        settings.selectedChatID = settings.sections.first?.id
        var forgotten = 0
        settings.onForget = { forgotten += 1 }
        settings.onClearHistory = { [weak settings] in
            guard history.clear() else { Issue.record("Could not clear fixture"); return }
            settings?.sections = history.sections()
            settings?.onForget?()
        }
        let before = try Data(contentsOf: file)
        settings.busyWithTask = true
        settings.startNewChat()
        settings.deleteChats()
        #expect(forgotten == 0 && settings.selectedChat != nil)
        settings.busyWithTask = false
        settings.startNewChat()
        #expect(forgotten == 1 && settings.selectedChat == nil && settings.sections.count == 2)
        #expect(try Data(contentsOf: file) == before)
        settings.deleteChats()
        #expect(forgotten == 2 && settings.sections.isEmpty && history.sections().isEmpty)
        #expect(defaults.string(forKey: "customInstructions") == "Keep replies short.")
    }

}
