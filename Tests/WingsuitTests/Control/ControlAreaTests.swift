import AppKit
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func mainPlaylistSearchSurvivesBusyHomePage() throws {
        let recents = (0..<48).map { i in
            Executor.Mark(role: "button", label: "Recently played \(i)", center: CGPoint(x: 215, y: 50 + i))
        }
        let sidebar = ControlArea.resolve(role: "AXGroup", subrole: "AXSidebar", parent: .unknown)
        let filter = Executor.Mark(role: "search field", label: "Search", center: .init(x: 120, y: 104),
            area: ControlArea.resolve(role: "AXToolbar", subrole: "", parent: sidebar),
            focused: true, placeholder: "Search in your library")
        let search = Executor.Mark(role: "text field", label: "Search", center: .init(x: 450, y: 35),
            area: ControlArea.resolve(role: "AXGroup", subrole: "AXLandmarkBanner", parent: .unknown),
            placeholder: "What do you want to play?")
        let best = Executor.ranked(recents + [filter, search], limit: 40)
        #expect(best.count == 40 && best.first == search)
        #expect(best[1] == filter && best[2] == recents[0])
        let text = Executor.describe(best)
        #expect(text.contains("x=450, y=35"))
        #expect(text.contains("text field [header]") && text.contains("What do you want to play?"))
        #expect(text.contains("search field [sidebar] [focused]") && text.contains("Search in your library"))
    }

    @Test func controlContextNeverInventsScopeOrAnotherInstructionLine() {
        let mark = Executor.Mark(role: "search field", label: "Find\nA", center: CGPoint(x: 4, y: 5),
                                 placeholder: "Enter\nwords")
        let lines = Executor.describe([mark]).split(separator: "\n")
        #expect(lines.count == 2 && lines[1].contains("Find A") && lines[1].contains("Enter words"))
        #expect(!lines[1].contains("[header]") && !lines[1].contains("[focused]"))
        #expect(Executor.ranked([mark], limit: 0).isEmpty)
        let bottom = Executor.Mark(role: "button", label: "Below", center: CGPoint(x: 30, y: 60))
        let top = Executor.Mark(role: "button", label: "Above", center: CGPoint(x: 40, y: 10))
        #expect(Executor.ranked([bottom, top], limit: 2) == [top, bottom])
    }
}
