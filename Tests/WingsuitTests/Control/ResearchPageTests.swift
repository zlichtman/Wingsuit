import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func researchJoinsOnlyConsecutiveVisibleTextRuns() {
        let viewport = CGRect(x: 0, y: 0, width: 500, height: 170)
        let first = CGRect(x: 20, y: 80, width: 180, height: 18)
        let inline = CGRect(x: 205, y: 80, width: 210, height: 18)
        let nextLine = CGRect(x: 20, y: 60, width: 210, height: 18)
        let result = ["The school installed new skylights across six classrooms."]
        func read(_ second: CGRect, parent: Int? = 5, visit: Int = 7, paragraph: Bool = false) -> [String] {
            var body = Research.BodyText()
            body.append("The school installed new", rect: first, viewport: viewport,
                        parent: 5, visit: 6, paragraph: paragraph)
            body.append("skylights across six classrooms.", rect: second, viewport: viewport,
                        parent: parent, visit: visit, paragraph: paragraph)
            return body.paragraphs
        }
        #expect(read(inline) == result)
        #expect(read(nextLine, paragraph: true) == result)
        #expect(read(nextLine).isEmpty)
        #expect(read(inline, parent: 6).isEmpty)
        #expect(read(inline, parent: nil).isEmpty)
        #expect(read(inline, visit: 8).isEmpty) // An intervening link or skipped element.
        #expect(read(inline.offsetBy(dx: 38, dy: 0)).isEmpty)
        #expect(read(nextLine.offsetBy(dx: 0, dy: -24), paragraph: true).isEmpty)
        var body = Research.BodyText()
        body.append(result[0], rect: first.offsetBy(dx: -22, dy: 0), viewport: viewport,
                    parent: 5, visit: 6, paragraph: true)
        #expect(body.paragraphs.isEmpty)
    }
}
