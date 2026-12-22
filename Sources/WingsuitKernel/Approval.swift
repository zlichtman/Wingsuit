import Foundation

/// A question Wingsuit itself puts to the owner before an action, built from what the executor
/// read on screen (the control's label, the app, the verb), never from the model's words. The
/// yes button carries `verb`, so the owner approves the deed itself rather than a bare "Allow".
package struct Approval: Sendable, Equatable {
    package let question: String
    package let verb: String
    /// What kind of deed it is, for the owner's "Ask before" switches. `.other` always asks.
    package let kind: Kind

    package enum Kind: String, Sendable, Equatable {
        /// Sending, posting or submitting: a send or post button, Return where it may send.
        case sending
        /// Deleting or removing something.
        case deleting
        case permanentDeletion
        /// Running a command in a terminal.
        case terminal
        case camera
        /// Anything else (paying, ordering, signing up, installing...): always asked.
        case other
    }

    package init(question: String, verb: String, kind: Kind = .other) {
        self.question = question
        self.verb = verb
        self.kind = kind
    }
}
