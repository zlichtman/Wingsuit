import Foundation

enum ReplyProvider: String, CaseIterable, Sendable {
    case kokoro, pocket, supertonic, muse, openAI, elevenLabs, custom

    var usesService: Bool {
        switch self {
        case .kokoro, .pocket, .supertonic: false
        case .muse, .openAI, .elevenLabs, .custom: true
        }
    }

    var title: String {
        switch self {
        case .pocket: "Pocket TTS"
        case .supertonic: "Supertonic 3"
        case .kokoro: "Kokoro"
        case .muse: "Muse"
        case .openAI: "OpenAI Realtime"
        case .elevenLabs: "ElevenLabs"
        case .custom: "Custom Server"
        }
    }
}

/// Every engine applies the same preference once. Only PCM-only services
/// need a tempo adjustment after synthesis.
struct ReplySpeed {
    static let range = 0.7...1.4
    let synthesis: Double
    let playback: Double

    init(_ value: Double, for provider: ReplyProvider) {
        let rate = Self.normalized(value)
        switch provider {
        case .kokoro: (synthesis, playback) = (rate, 1)
        case .pocket, .supertonic, .muse, .openAI, .elevenLabs, .custom: (synthesis, playback) = (1, rate)
        }
    }

    static func normalized(_ rate: Double) -> Double {
        let rounded = (rate * 10).rounded() / 10
        return range.contains(rounded) ? rounded : 1
    }
}

enum ReplySpeechText {
    /// Speech gets prose. The visible reply, links and transcript are left intact.
    static func prose(_ text: String) -> String {
        let stripped = text
            .replacingOccurrences(of: #"\[([^\]\n]+)\]\(https?://[^)\n]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^[ \t]*(?:#{1,6}|[-*•]|>)[ \t]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^[ \t]*```[^\n]*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
        let lines = stripped.split(whereSeparator: \.isNewline).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty }
        // Kokoro flattens paragraph boundaries to a space. Keep list items and
        // paragraphs from running together when there isn't already punctuation.
        return lines.enumerated().map { index, line in
            guard index < lines.count - 1, let last = line.last, last.isLetter || last.isNumber else { return line }
            return line + "."
        }.joined(separator: " ")
    }

    /// Give Kokoro complete phrases. Bound how much audio can be produced ahead
    /// of playback, without cutting a word at an arbitrary character offset.
    static func passages(_ text: String, limit: Int = 240) -> [String] {
        guard text.count > limit else { return text.isEmpty ? [] : [text] }
        var rest = text[...]
        var result: [String] = []
        while rest.count > limit {
            let window = rest.prefix(limit)
            let boundary = window.indices.last { index in
                let next = rest.index(after: index)
                return ".?!…".contains(rest[index]) && next < rest.endIndex && rest[next].isWhitespace
            }
            let split = boundary.map { rest.index(after: $0) } ??
                window.lastIndex(where: \.isWhitespace) ?? rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
            if split > rest.startIndex { result.append(String(rest[..<split])) }
            rest = rest[split...].drop(while: \.isWhitespace)
        }
        if !rest.isEmpty { result.append(String(rest)) }
        return result
    }
}
