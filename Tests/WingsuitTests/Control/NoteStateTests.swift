import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func wallpaperRestyleAndSeparateSummary() {
        var color = ActionArguments()
        color.id = "summary"
        color.color = "#F2B8C0"
        for phrase in ["Cool. Can you put that into colors that match my background?",
                       "Like the sky behind it", "Hazlo como el atardecer", "夕焼けみたいにして"] {
            #expect(TaskProgress(phrase).presentationRefusal(color) == nil)
        }
        var note = ActionArguments()
        note.kind = "note"
        note.text = "Summary"
        note.purpose = "requested_note"
        let task = "Draft an email, find a schedule. Then create a note telling me the results in colors that match my background."
        #expect(TaskProgress(task).presentationRefusal(note) == nil)
        var progress = TaskProgress("Finish the email and create a note")
        #expect(progress.presentationRefusal(note) == nil)
        #expect(progress.editFailure(result: "field_edit") != nil)
        let write = ToolCall(id: "write", name: "type_text", arguments: Data())
        progress.record([ToolResult(id: write.id, name: write.name, text: "Unverified: field changed")],
                        action: write, changed: true)
        #expect(progress.presentationRefusal(note) == nil)
        #expect(progress.editFailure(result: "field_edit") != nil)
    }

    @Test func recolorAnExistingNoteWithoutRewritingIt() throws {
        let two = [NoteState(id:"groceries",text:"Grocery list\nBananas",color:nil),
                   NoteState(id:"clothes",text:"Clothes list\nCoat",color:"#3456ab")]
        #expect(two[0].color == "#FFFFFF")
        #expect(two[1].color == "#3456AB")
        #expect(!two[0].description(includeText:false).contains("Bananas"))
        #expect(two[0].description(includeText:true).contains("Bananas"))
        let short = two[0].description(includeText: true, limit: 12)
        #expect(short.contains("Grocery list") && short.contains("truncated") && !short.contains("Bananas"))
        #expect(!two[0].description(includeText: true, limit: 0).contains("Grocery"))
        let canvas = Canvas { $0(nil) }
        canvas.dismiss("groceries")
        #expect(!canvas.tint(["groceries"], color:"#A7C080"))
        #expect(canvas.isEmpty)
        var args = ActionArguments()
        args.color = "#A7C080"
        args.id = "groceries"
        #expect(args.onlyNoteColor)
        #expect(TaskProgress("Make both notes Everforest green").presentationRefusal(args) == nil)
        args.id = Canvas.answer
        #expect(TaskProgress("Change the note").presentationRefusal(args) != nil)
        args.color = "red"
        #expect(!args.onlyNoteColor)
    }

}
