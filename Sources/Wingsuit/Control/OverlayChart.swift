import Foundation

/// A self-contained chart for Canvas. Only fixed markup and validated numeric
/// coordinates enter the SVG. Labels, units and titles are always plain text.
enum OverlayChart {
    static func html(kind: String, title: String, labels: [String], values: [Double],
                     unit: String?, color: String?) -> String? {
        let kind = clean(kind).lowercased()
        let title = clean(title)
        let labels = labels.map(clean)
        guard kind == "bar" || kind == "line", !title.isEmpty, (1...16).contains(values.count),
              labels.count == values.count, !labels.contains(""), values.allSatisfy(\.isFinite) else { return nil }

        let accent = swatch(color)
        let unit = clean(unit ?? "")
        let bar = kind == "bar"
        // Scale before subtracting extremes so mixed signs never overflow. The
        // multiplier is shown separately to keep the axis short at either end.
        let magnitude = values.map { abs($0) }.max() ?? 0
        let power = magnitude > 0 ? Int(floor(log10(magnitude))) : 0
        let exponent = (-2...3).contains(power) ? 0 : max(-307, power)
        let scaled = values.map { $0 / pow(10.0, Double(exponent)) }
        let low = min(0, scaled.min() ?? 0)
        let high = magnitude == 0 ? 1 : max(0, scaled.max() ?? 0)
        let rawStep = (high - low) / 4
        let base = pow(10.0, floor(log10(rawStep)))
        let step = ([1.0, 2, 2.5, 5, 10].first { $0 * base >= rawStep } ?? 10) * base
        let first = Int(floor(low / step)), last = Int(ceil(high / step))
        let count = values.count
        let pitch = 354.0 / Double(count)
        let barWidth = min(52, pitch * 0.62)
        let inset = bar || count == 1 ? pitch / 2 : min(20, pitch / 2)
        func x(_ i: Int) -> Double {
            63 + inset + Double(i) * (354 - 2 * inset) / Double(max(count - 1, 1))
        }
        func y(_ value: Double) -> Double {
            66 + (Double(last) - value / step) * 153 / Double(last - first)
        }
        let zero = y(0)
        let suffix = exponent == 0 ? "" : "×10" + superscript(exponent)
        let legend = [suffix, short(unit, 12)].filter { !$0.isEmpty }.joined(separator: " ")
        let details = zip(labels, values).map { "\($0) \($1)" }.joined(separator: ", ")
        let icon = bar ? "M1 15V10 M7 15V3 M13 15V7" : "M0 13L5 7L9 10L16 2"
        var svg = """
        <div style="position:absolute;inset:0;background:#ffffff;border-radius:18px;overflow:hidden">
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 440 270" width="100%" height="100%" role="img"
             style="display:block;font:12px -apple-system,system-ui,sans-serif;font-variant-numeric:tabular-nums" fill="#52607b">
        <title>\(escape(title))</title><desc>\(escape(details)) \(escape(unit))</desc>
        <rect x="17" y="14" width="30" height="30" rx="9" fill="\(accent)" fill-opacity=".10"/>
        <path transform="translate(24 20)" d="\(icon)" fill="none" stroke="\(accent)" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/>
        <text x="56" y="35" font-size="16" font-weight="650" fill="#162444">\(escape(short(title, 39 - legend.count)))</text>
        <text x="418" y="33" text-anchor="end" font-weight="550">\(escape(legend))</text>
        """
        for tick in first...last {
            let v = Double(tick) * step
            let yy = f(y(v))
            let stroke = tick == 0 ? "#9caac8" : "#e0e6f3"
            svg += """
            <path d="M63 \(yy)H417" stroke="\(stroke)"/>
            <text x="54" y="\(yy)" dy="4" text-anchor="end" font-size="11">\(number(v))</text>
            """
        }
        if !bar && count > 1 {
            let points = scaled.indices.map { "\(f(x($0))),\(f(y(scaled[$0])))" }.joined(separator: " ")
            svg += """
            <polygon points="\(f(x(0))),\(f(zero)) \(points) \(f(x(count - 1))),\(f(zero))" fill="\(accent)" opacity=".08"/>
            <polyline points="\(points)" fill="none" stroke="\(accent)" stroke-width="2.7" stroke-linecap="round" stroke-linejoin="round"/>
            """
        }
        // Thin dense labels evenly while retaining the first and last categories.
        let longest = labels.map(\.count).max() ?? 0
        let capacity = longest <= 2 ? 16 : (longest <= 3 ? 12 : 7)
        let slots = count <= capacity ? count : min(capacity, (count + 1) / 2)
        let shown = Set((0..<slots).map { Int((Double($0 * (count - 1)) / Double(max(slots - 1, 1))).rounded()) })
        let labelLimit = min(36, max(3, 43 / slots))
        for i in scaled.indices {
            let xx = x(i), yy = y(scaled[i])
            let value = number(scaled[i])
            svg += "<g><title>\(escape(labels[i])) · \(values[i]) \(escape(unit))</title>"
            if bar {
                let height = abs(zero - yy)
                svg += """
                <rect x="\(f(xx - barWidth / 2))" y="\(f(height < 1 ? zero - 0.5 : min(zero, yy)))" width="\(f(barWidth))" height="\(f(max(1, height)))" rx="\(f(min(5, height / 3)))" fill="\(accent)"/>
                """
            } else {
                svg += "<circle cx=\"\(f(xx))\" cy=\"\(f(yy))\" r=\"4.4\" fill=\"\(accent)\" stroke=\"white\" stroke-width=\"1.8\"/>"
            }
            if count <= 7 && Double(value.count * 7 + 6) < pitch {
                let baseline = yy + (scaled[i] < 0 ? 15 : -9)
                svg += "<text x=\"\(f(xx))\" y=\"\(f(baseline))\" text-anchor=\"middle\" fill=\"#203358\" font-weight=\"600\">\(value)</text>"
            }
            if shown.contains(i) {
                let labelX = min(max(xx, 24 + Double(labelLimit) * 3.5), 419 - Double(labelLimit) * 3.5)
                svg += "<text x=\"\(f(labelX))\" y=\"250\" text-anchor=\"middle\">\(escape(short(labels[i], labelLimit)))</text>"
            }
            svg += "</g>"
        }
        return svg + "</svg></div>"
    }

    private static func superscript(_ power: Int) -> String {
        let digits = Array("⁰¹²³⁴⁵⁶⁷⁸⁹")
        return String(String(power).map { $0.wholeNumberValue.map { digits[$0] } ?? "⁻" })
    }

    private static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func short(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func swatch(_ color: String?) -> String {
        guard let color, color.utf8.count == 7, color.first == "#", color.dropFirst().allSatisfy(\.isHexDigit),
              let hex = Int(color.dropFirst(), radix: 16) else { return "#3046d8" }
        let brightness = 299 * (hex >> 16) + 587 * (hex >> 8 & 255) + 114 * (hex & 255)
        return brightness > 175_000 ? "#3046d8" : color
    }

    private static func f(_ value: Double) -> String { String(format: "%.2f", value) }
    private static func number(_ value: Double) -> String { String(format: "%.4g", value) }
}
