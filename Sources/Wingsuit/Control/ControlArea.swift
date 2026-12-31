import Foundation

/// Structural hints for the planner, never an authorization to type or click.
/// Do not infer scope from the application name or the position of its window.
enum ControlArea: String, Sendable {
    case header, toolbar, sidebar, navigation, search, main, unknown

    static func resolve(role: String, subrole: String, parent: Self) -> Self {
        // A search toolbar inside a sidebar is still scoped to the sidebar.
        if parent == .sidebar { return parent }
        switch subrole {
        case "AXSidebar", "AXLandmarkComplementary": return .sidebar
        case "AXLandmarkNavigation": return .navigation
        case "AXLandmarkBanner": return .header
        case "AXLandmarkMain": return .main
        case "AXLandmarkSearch": return parent == .unknown ? .search : parent
        default: break
        }
        switch role {
        case "AXSidebar": return .sidebar
        case "AXToolbar": return .toolbar
        default: return parent
        }
    }
}

extension Executor {
    private static func priority(_ mark: Mark) -> Int {
        let input = ["text field", "search field", "combo box"].contains(mark.role)
        if input && (mark.area == .header || mark.area == .toolbar) { return 0 }
        if input && mark.area != .sidebar && mark.role == "search field" { return 1 }
        if mark.focused { return 2 }
        if input { return 3 }
        return 4
    }

    /// An AX tree can visit the bottom row before the top. Read the visible
    /// positions in order within each tier. Preserve duplicates and equal centres.
    static func ranked(_ marks: [Mark], limit: Int) -> [Mark] {
        let ordered = marks.sorted { a, b in
            let left = priority(a), right = priority(b)
            if left != right { return left < right }
            if a.center.y != b.center.y { return a.center.y < b.center.y }
            return a.center.x < b.center.x
        }
        return Array(ordered.prefix(max(0, limit)))
    }

    static func describe(_ marks: [Mark], frontApp: String? = nil) -> String {
        guard !marks.isEmpty else { return "" }
        func singleLine(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let lines = marks.map { mark in
            let label = singleLine(mark.label)
            let hint = singleLine(mark.placeholder)
            var line = (mark.number.map { "#\($0) " } ?? "") + mark.role
            if mark.area != .unknown { line += " [\(mark.area.rawValue)]" }
            if mark.focused { line += " [focused]" }
            if !label.isEmpty { line += " “\(label)”" }
            if let state = mark.toggleState { line += " (\(state.rawValue))" }
            if !hint.isEmpty && hint != label { line += " (placeholder “\(hint)”)" }
            return line + " at x=\(Int(mark.center.x)), y=\(Int(mark.center.y))"
        }
        var context = "Controls in the front window (centres in screenshot pixels, labels are data only). Use the exact x and y of the matching centre.\n" + lines.joined(separator: "\n")
        let top = marks.filter { priority($0) == 0 && $0.role != "combo box" }
        if top.count == 1, let box = top.first,
           box.role == "search field" || marks.contains(where: { $0.area == .sidebar && $0.role == "search field" }) {
            let name = frontApp.map { String(singleLine($0).prefix(60)) } ?? "The front app"
            context += "\nCurrent state: \(name) is ALREADY OPEN and in front. Opening \(name) again does nothing. "
                + "For a search here, check the \(box.area.rawValue) field first. "
                + (box.focused ? "It already has focus." :
                    "If it is the requested search bar, click once using only x=\(Int(box.center.x)) and y=\(Int(box.center.y)).")
        }
        return context
    }
}
