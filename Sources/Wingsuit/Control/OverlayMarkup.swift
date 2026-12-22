import Foundation

/// Canvas accepts arbitrary HTML only in the original HTML mode. The other
/// modes draw from numbers, a hex accent and literal text.
enum OverlayMarkup {
    static func valid(_ a: ActionArguments) -> Bool {
        html(a, color: "#3046d8") != nil
    }

    /// Both placement and rendering start from the original screenshot coordinates.
    static func layout(_ a: ActionArguments) -> ActionArguments {
        var frame = a
        let size: (Double, Double)
        switch a.kind {
        case "arrow":
            guard let x = a.x, let y = a.y, let endX = a.to_x, let endY = a.to_y else { return a }
            // Leave room for the head and a 22-point panel even for horizontal or vertical arrows.
            frame.x = max(0, min(x, endX) - 11)
            frame.y = max(0, min(y, endY) - 11)
            frame.width = abs(endX - x) + 22
            frame.height = abs(endY - y) + 22
            return frame
        case "bar", "line": size = (460, 280)
        case "note": size = (340, 160)
        case "label": size = (220, 48)
        case "circle": size = (a.height ?? 96, a.width ?? 96)
        case "box", "highlight": size = (180, 64)
        default: return a
        }
        frame.width = a.width ?? size.0
        frame.height = a.height ?? size.1
        return frame
    }

    static func html(_ a: ActionArguments, color: String) -> String? {
        let kind = a.kind ?? "html"
        let accent = a.color ?? color
        guard (a.x == nil) == (a.y == nil),
              [a.x, a.y, a.to_x, a.to_y].compactMap({ $0 }).allSatisfy({ (0...65535).contains($0) }),
              [a.width, a.height].compactMap({ $0 }).allSatisfy({ (1...65535).contains($0) }),
              accent.utf8.count == 7, accent.first == "#", accent.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
              kind == "arrow" || (a.to_x == nil && a.to_y == nil),
              kind == "bar" || kind == "line" || (a.values == nil && a.labels == nil && a.unit == nil),
              kind == "html" || a.html == nil else { return nil }

        switch kind {
        case "html":
            guard let html = a.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return html
        case "bar", "line":
            guard let title = a.text, let labels = a.labels, let values = a.values else { return nil }
            return OverlayChart.html(kind: kind, title: title, labels: labels, values: values, unit: a.unit, color: accent)
        case "note", "label":
            // The canvas draws notes natively (`NoteBox`); this is the same one look in HTML, for
            // checking and practice: contrasting paper and ink, no
            // border, title or icon.
            guard let text = a.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let escaped = text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            let paper = a.color ?? NoteLook.defaultPaper
            let ink = NoteLook.rgb(paper).map { NoteLook.darkInk(on: $0) ? "#171717" : "#ffffff" } ?? "#171717"
            return """
            <div style="display:inline-block;max-width:100%;box-sizing:border-box;background:\(paper);color:\(ink);border-radius:13px;padding:9px 13px;
            font-size:16px;line-height:1.4;white-space:pre-wrap;overflow-wrap:anywhere">\(escaped)</div>
            """
        case "box", "highlight", "circle":
            let shape = kind == "circle"
                ? #"<ellipse cx="50%" cy="50%" rx="50%" ry="50%"/>"#
                : #"<rect width="100%" height="100%" rx="7"/>"#
            let fill = kind == "highlight" ? accent : "none"
            return """
            <svg style="position:absolute;left:3px;top:3px;width:calc(100% - 6px);height:calc(100% - 6px);overflow:visible"
                 fill="\(fill)" fill-opacity=".22" stroke="\(accent)" stroke-width="3">\(shape)</svg>
            """
        case "arrow":
            let frame = layout(a)
            guard let x = a.x, let y = a.y, let endX = a.to_x, let endY = a.to_y, x != endX || y != endY,
                  let left = frame.x, let top = frame.y, let w = frame.width, let h = frame.height else { return nil }
            let angle = atan2(endY - y, endX - x) * 180 / .pi
            let head = min(12, hypot(endX - x, endY - y) * 0.45)
            return """
            <svg style="position:absolute;inset:0" width="100%" height="100%" viewBox="0 0 \(w) \(h)"
                 stroke="\(accent)" stroke-width="3.5" stroke-linecap="round" stroke-linejoin="round" fill="none">
            <line x1="\(x - left)" y1="\(y - top)" x2="\(endX - left)" y2="\(endY - top)"/>
            <path transform="translate(\(endX - left) \(endY - top)) rotate(\(angle))"
                  d="M\(-head) \(-head * 0.6) L0 0 L\(-head) \(head * 0.6)"/></svg>
            """
        default: return nil
        }
    }
}
