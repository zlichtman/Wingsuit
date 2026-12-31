import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func chatOrderAndSearchPreserveTheSavedConversation() throws {
        let rows = [
            History.Section(id: 2, title: "2026-05-06 19:04 · Alpha", lines: ["19:04:41 request: Newer request", "19:04:59 reply: Sun"]),
            History.Section(id: 1, title: "2026-05-06 19:04 · Beta", lines: ["19:04:30 request: Older", "19:04:32 action: Calendar"], customTitle: "Conversation 10"),
            History.Section(id: 3, title: "Undated import", lines: ["an old note"]),
            History.Section(id: 0, title: "2026-05-05 13:25 · Alpha", lines: ["13:25:00 request: Earlier"], customTitle: "Conversation 2")
        ]
        let now = try #require(rows[0].date)
        func index(_ order: ChatIndex.Order, term: String = "") -> ChatIndex {
            ChatIndex(rows, query: term, order: order, now: now)
        }
        let recent = index(.recent)
        #expect(recent.groups.map(\.id) == ["Today", "Yesterday", "Undated"])
        #expect(recent.groups[0].rows.map(\.id) == [2, 1])
        #expect(recent.groups[0].rows.first?.preview == "Sun")
        #expect(index(.oldest).groups.flatMap(\.rows).map(\.id) == [0, 1, 2, 3])
        #expect(index(.model).groups.map(\.id) == ["Alpha", "Beta", "Unknown model"])
        #expect(index(.model).groups[0].rows.map(\.id) == [2, 0])
        #expect(index(.title).groups[0].rows.map(\.id) == [0, 1, 2, 3])
        #expect(index(.recent, term: "  conversation 2 ").first == 0)
        #expect(index(.title, term: "calendar").first == 1)
        #expect(index(.recent, term: "alpha").groups.flatMap(\.rows).map(\.id) == [2, 0])
        #expect(index(.recent, term: "missing").groups.isEmpty)
        #expect(index(.model, term: "beta").groups.first?.rows.first?.chat == rows[1])
        #expect(ChatIndex([], query: "", order: .recent).first == nil)
    }
}
