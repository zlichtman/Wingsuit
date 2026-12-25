import AppKit
import WingsuitKernel

/// A PID alone can span several panes. Keep only the last visible row, when
/// available, to catch a changed prompt without keeping terminal scrollback.
struct TerminalPrompt: Equatable {
    let pid: pid_t
    let focus: AXUIElement
    let ownerChange: Moment?
    let row: String?

    func sameKeyboard(as other: Self) -> Bool {
        pid == other.pid && CFEqual(focus, other.focus) && ownerChange == other.ownerChange
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.sameKeyboard(as: rhs) else { return false }
        if let a = lhs.row, let b = rhs.row { return a.utf8.elementsEqual(b.utf8) }
        return lhs.row == nil && rhs.row == nil
    }

    /// The final row has to be the active input row. Never silently drop a trailing
    /// newline or infer where input starts inside a decorated or prefilled prompt.
    static func activeRow(_ value: String?, caret: NSRange?) -> String? {
        guard let value, let caret, caret.length == 0, caret.location == value.utf16.count,
              let row = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last,
              !row.isEmpty else { return nil }
        return String(row)
    }

    /// Only bare prompt marks are unambiguous enough for automatic typing. In particular,
    /// a prompt-like suffix on a busy line says nothing about the rest of the command.
    var barePrompt: Bool {
        guard let row else { return false }
        return ["$ ", "% ", "❯ "].contains(row)
    }

    func showsInsertion(_ text: String, after before: Self) -> Bool {
        guard sameKeyboard(as: before), before.barePrompt, !text.isEmpty,
              !text.contains(where: \.isNewline), let row, let old = before.row else { return false }
        return row.utf8.elementsEqual((old + text).utf8)
    }

    static func canRun(_ key: String, flags: CGEventFlags) -> Bool {
        key == "return" || key == "enter" || (flags.contains(.maskControl) && (key == "m" || key == "j"))
    }

    /// A sentence may quote a command without requesting execution. For mixed
    /// requests, require the planner to identify the line it has read back as
    /// explicitly requested, then independently compare it to both originals.
    static func question(app: String, line: String?, ownerWords: String, shortcut: String?,
                         requestedCommand: String? = nil, verified: Bool = true) -> Approval? {
        let input = ConsequenceGate.terminal(line: line, ownerWords: ownerWords, shortcut: shortcut,
                                              requestedCommand: requestedCommand, verified: verified)
        guard ConsequenceGate.decide(input) == .ask else { return nil }
        return review(app: app, line: line, shortcut: shortcut, verified: verified)
    }

    static func review(app: String, line: String?, shortcut: String?, verified: Bool) -> Approval {
        if !verified, let line {
            let key = shortcut ?? "Return"
            return Approval(question: "Press \(key) in \(app)? Check the full command in the terminal. I could only confirm what I tried to type.\n\(line)",
                            verb: "Press \(key)", kind: .terminal)
        }
        let verb = shortcut.map { "Press \($0)" } ?? (line == nil ? "Press Return" : "Run")
        let detail = line.map { "\n\($0)" } ?? " It may run whatever is at the prompt."
        return Approval(question: "\(verb) in \(app)?\(detail)", verb: verb, kind: .terminal)
    }
}

extension Executor {
    /// Match the actual command, including every flag, quote and shell operator.
    /// Allow dictation's initial capital and joined words ("BrewList"), but never
    /// fold case in paths or options, or match part of another word.
    nonisolated static func said(_ text: String, in words: String) -> Bool {
        guard !text.isEmpty, text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        func contains(_ literal: String) -> Bool {
            var tail = words[...]
            while let range = tail.range(of: literal, options: .literal) {
                let before = words[..<range.lowerBound].last
                tail = words[range.upperBound...]
                if let before, !before.isWhitespace, !"\"'‘“`".contains(before) { continue }
                guard let next = tail.first else { return true }
                if "\"'’”`".contains(next) { return true }
                if ".,!?".contains(next), tail.dropFirst().first?.isWhitespace != false { return true }
                if next.isWhitespace {
                    if let following = tail.first(where: { !$0.isWhitespace }), "-|&;<>".contains(following) { continue }
                    return true
                }
            }
            return false
        }
        if contains(text) { return true }
        guard text.wholeMatch(of: /[a-z]+(?: [a-z]+)*/) != nil else { return false }
        if contains(text.prefix(1).uppercased() + text.dropFirst()) { return true }
        let parts = text.split(separator: " ")
        return parts.count > 1 && contains(parts.map { $0.capitalized }.joined())
    }
}
