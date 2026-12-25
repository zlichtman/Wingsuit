import Foundation
@testable import Wingsuit

// Moved unchanged from Control/OverlayChart.swift and Control/OverlayMarkup.swift, where they
// were compiled into the app.
extension OverlayChart {
    static func check() {
        func test(_ name: String, _ ok: Bool) { WingsuitTests.check("chart \(name)", ok) }
        func render(_ kind: String, _ values: [Double], _ labels: [String]? = nil) -> String? {
            html(kind: kind, title: "Time & <cost>", labels: labels ?? values.indices.map { "Q\($0)" },
                 values: values, unit: "s", color: "#264ab9")
        }
        let bars = render("bar", [-12, 0, 8]) ?? ""
        test("signed bars", bars.contains("Time &amp; &lt;cost&gt;") && bars.contains(">-12</text>") && bars.contains("#264ab9"))
        let zero = render("line", [0, 0]) ?? ""
        test("flat line", zero.contains("<polyline") && !zero.contains("nan"))
        test("point count", render("line", [4]) != nil && render("bar", []) == nil &&
             render("line", [1, 2], ["A"]) == nil && render("bar", Array(repeating: 1, count: 17)) == nil)
        test("invalid input", render("pie", [1]) == nil && render("line", [.nan]) == nil &&
             render("bar", [.infinity]) == nil && render("bar", [3], [" "]) == nil)
        let extremes = render("line", [-Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude]) ?? ""
        test("finite bounds", !extremes.isEmpty && !extremes.contains("inf") && !extremes.contains("nan"))
        let escaped = html(kind: "bar", title: "Title", labels: ["<script>"], values: [1],
                           unit: "</text>", color: "url(https://example.com)") ?? ""
        test("inert text", escaped.contains("&lt;script&gt;") && escaped.contains("&lt;/text&gt;") &&
             !escaped.contains("<script>") && !escaped.contains("url("))
    }
}

extension OverlayMarkup {
    static func check() {
        func test(_ name: String, _ ok: Bool) { WingsuitTests.check("markup \(name)", ok) }
        func render(_ a: ActionArguments) -> String? { html(a, color: "#2456ab") }
        var a = ActionArguments()
        test("missing HTML", !valid(a))
        a.html = "<b>OK</b>"
        test("original HTML", render(a) == a.html)
        a.html = nil
        a.kind = "note"
        a.text = "<script>\nA & B"
        let note = render(a) ?? ""
        test("literal text", note.contains("&lt;script&gt;\nA &amp; B"))
        a.color = "url(bad)"
        test("unsafe color", !valid(a))
        a.color = "#AABBCC"
        a.kind = "line"
        a.labels = ["A", "B"]
        a.values = [1, 2]
        test("chart", render(a)?.contains("<polyline") == true)
        a = ActionArguments(x: 100)
        a.kind = "circle"
        test("partial position", !valid(a))
        a.y = 70
        test("circle", render(a)?.contains("<ellipse") == true)
        a.kind = "arrow"
        a.to_x = 30
        test("missing endpoint", !valid(a))
        a.to_y = 70
        a.to_x = a.x
        test("empty arrow", !valid(a))
        a.to_x = .greatestFiniteMagnitude
        test("oversized input", !valid(a))
    }
}
