import Foundation

/// A snapshot of the native view, independent of the model's previous replies.
struct NoteState: Equatable, Sendable {
    let id: String
    let text: String
    let color: String

    init(id: String, text: String, color: String?) {
        self.id = id
        self.text = text
        self.color = color?.uppercased() ?? "#FFFFFF"
    }

    /// A note may contain quoted instructions or sensitive text. Keep unrelated
    /// tasks free of its contents and put related text in a bounded JSON value.
    func description(includeText: Bool, limit: Int = 1200) -> String {
        var fields = ["paper": color]
        if includeText, limit > 0 {
            fields["text"] = String(text.prefix(limit))
            if text.count > limit { fields["truncated"] = "true" }
        }
        guard let data = try? JSONEncoder().encode(fields) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension ActionArguments {
    var onlyNoteColor: Bool {
        guard let id, !id.isEmpty, let color, NoteLook.rgb(color) != nil,
              kind == nil || kind == "note" || kind == "label" else { return false }
        return text == nil && html == nil && x == nil && y == nil && to_x == nil && to_y == nil
            && width == nil && height == nil && labels == nil && values == nil && unit == nil
    }
}
