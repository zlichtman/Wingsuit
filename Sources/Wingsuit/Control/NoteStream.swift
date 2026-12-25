import Foundation

/// A preview can only complete an unfinished text value. Never guess a
/// destination, intent, color, JSON escape or closing HTML tag.
enum NoteStream {
    static func partial(_ json: String) -> ActionArguments? {
        guard !json.isEmpty, json.utf8.count <= 65_536 else { return nil }
        let end = "__wingsuit_text_end__"
        let fields: Set<String> = ["id", "kind", "purpose", "text", "color", "x", "y", "width", "height"]
        // A marker proves which value the synthetic quote closed. Incomplete
        // escapes, including split Unicode surrogate pairs, wait for more data.
        for suffix in [end + "\"}", "", "}"] {
            let data = Data((json + suffix).utf8)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  fields.isSuperset(of: object.keys), !object.values.contains(where: { $0 is NSNull }),
                  var args = try? JSONDecoder().decode(ActionArguments.self, from: data),
                  ["note", "label"].contains(args.kind ?? ""), args.purpose == "requested_note",
                  var text = args.text else { continue }
            if suffix.hasPrefix(end) {
                guard text.hasSuffix(end) else { return nil }
                text.removeLast(end.count)
            }
            args.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard args.id?.isEmpty != true, args.id != "answer", OverlayMarkup.valid(args) else { return nil }
            return args
        }
        return nil
    }

    static func matches(_ a: String, _ b: String) -> Bool {
        !a.isEmpty && !b.isEmpty && (a.hasPrefix(b) || b.hasPrefix(a))
    }

    struct Frame {
        let head: String
        let tail: String
        var text: String { head + tail }
    }

    /// Cut only between words, including when a provider delivers an entire
    /// note at once. Keep the unchanged suffix visible during corrections.
    static func frames(from previous: String, to text: String) -> [Frame] {
        guard text.utf8.count <= 8192, previous != text else { return [] }
        let chars = Array(text)
        var start = zip(previous, chars).prefix { $0 == $1 }.count
        guard start < chars.count else { return [] }
        if !chars[start].isWhitespace {
            while start > 0 && !chars[start - 1].isWhitespace { start -= 1 }
        }
        let suffix = zip(previous.dropFirst(start).reversed(), chars[start...].reversed())
            .prefix { $0 == $1 }.count
        let end = chars.suffix(suffix).firstIndex(where: { $0.isWhitespace }) ?? chars.count
        let tail = String(chars[end...])
        var stops = (start..<end).filter { $0 > start && chars[$0].isWhitespace && !chars[$0-1].isWhitespace }
        // A replacement of a single word still gets a visible insertion point.
        if stops.isEmpty { stops = [end] }
        let count = min(40, stops.count)
        return (0..<count).map { index in
            Frame(head: String(chars[..<stops[index * stops.count / count]]), tail: tail)
        }
    }
}
