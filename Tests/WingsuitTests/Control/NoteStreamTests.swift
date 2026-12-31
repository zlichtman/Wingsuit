import AppKit
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func previewOnlyDecodesRequestedNativeText() throws {
        let start = #"{"kind":"note","purpose":"requested_note","id":"list","text":""#
        let first = try #require(NoteStream.partial(start + "Groceries"))
        #expect(first.id == "list" && first.text == "Groceries")
        let more = try #require(NoteStream.partial(start + #"Groceries\n• 2 \"large\" pears \uD83C\uDF50"#))
        #expect(more.text == "Groceries\n• 2 \"large\" pears 🍐")
        for input in [start + #"Bad \uD83C"#, start + "Split \\",
                      #"{"kind":"html","purpose":"requested_note","text":"Unsafe"#,
                      #"{"kind":"note","html":"<h1>Test","purpose":"requested_note","text":"Title"#,
                      #"{"kind":"note","text":"Not requested"#,
                      #"{"kind":"note","purpose":"requested_note","text":"Body","id":"unfin"#,
                      #"{"kind":"note","purpose":"requested_note","id":"answer","text":"Reserved"#] {
            #expect(NoteStream.partial(input) == nil)
        }
        #expect(NoteStream.matches("Groceries", "Groceries and supplies"))
        #expect(!NoteStream.matches("Groceries", "Email"))
        #expect(!NoteStream.matches("", "Email"))
    }

    @Test func onlyUnpinnedResultsCloseOnNewTasks() {
        let requested = NoteTools()
        let result = NoteTools()
        result.committed(taskResult: true, newNote: true)
        let reply = NoteTools(.reply)
        #expect(!requested.clearOnNextTask)
        for note in [result, reply] {
            #expect(note.clearOnNextTask)
            note.pinned = true
            #expect(!note.clearOnNextTask)
            note.pinned = false
            #expect(note.clearOnNextTask)
        }
        result.committed(taskResult: true, newNote: false)
        #expect(result.clearOnNextTask)
        result.committed(taskResult: false, newNote: false)
        requested.committed(taskResult: true, newNote: false)
        reply.committed(taskResult: false, newNote: false)
        #expect(!result.clearOnNextTask && !requested.clearOnNextTask)
        #expect(reply.clearOnNextTask)
        let page = CGRect(x: -900, y: 100, width: 320, height: 56)
        let close = Canvas.markFrame(for: page)
        let tools = Canvas.markFrame(for: page, tools: true)
        #expect(tools.contains(close) && !page.intersects(tools))
        #expect(tools.maxY == close.maxY && tools.maxX < page.minX)
    }
}
