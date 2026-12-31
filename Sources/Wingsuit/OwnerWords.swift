import AppKit

/// Where the owner's words go, typed or said: the one decision `AppDelegate` follows for text sent
/// from the bar, for a finished spoken turn, and for what is left when the microphone goes off, so
/// the offline checks test what the app does. Which words are a stop, a yes or a no is
/// `SpokenTurn`'s; this adds how they came in and what is waiting for the owner.
enum OwnerWords {
    /// How the words came in.
    enum Source: Equatable {
        /// Sent from the bar. `byOwnersHand`: with a Return or a click the owner made in the bar
        /// just now (`sentByOwnersHand`); only then does a typed yes or no answer an approval.
        case typed(byOwnersHand: Bool)
        /// A finished spoken turn. `echoCancelled`: macOS's echo cancellation was on for the
        /// microphone, so nothing the Mac played is in the words.
        case spoken(echoCancelled: Bool)
        /// What was left when the owner turned the microphone off.
        case micOff(echoCancelled: Bool)
    }

    /// What is under way when the words come in.
    struct Moment: Equatable {
        /// A task, an answer in words or a look at the screen is under way: a typed stop stops it.
        var busy = false
        /// A task on the Mac is running or starting, so words join it.
        var taskRunning = false
        /// The model's own question to the owner (`ask_owner`) is waiting for an answer.
        var questionPending = false
        /// Wingsuit's own approval question is on screen.
        var approvalPending = false
    }

    /// What happens to the words.
    enum Route: Equatable {
        /// Stop everything.
        case stop
        /// Yes to Wingsuit's approval question.
        case approve
        /// No to it.
        case decline
        /// The answer to the model's question: information for it, never an approval.
        case answer
        /// Added to the running task now.
        case join
        /// A revision to the action under review. Withdraw the question and add the words now.
        case joinDeclining
        /// Speech without echo cancellation or from before the review cannot settle the card.
        case joinAfterAction
        /// A new request.
        case start
        /// Nothing happens. `note`: the History line, so a mishearing can be traced. `hint`: a
        /// line shown under the bar for a moment, so a yes that did not count is never silent.
        case ignore(note: String?, hint: String? = nil)
    }

    /// Shown while Wingsuit asks, when what was said is not an answer.
    static let sayYesOrNo = "To answer, say yes or no, or click"
    /// Shown while Wingsuit asks, when a spoken yes or no cannot be used.
    static let echoIsOff = "Echo cancellation is off: click to answer"
    /// Shown while Wingsuit asks, when a typed yes or no was not sent by the owner's own hand.
    static let clickToAnswer = "Click a button to answer"

    /// A final transcript can arrive after a click, a correction or the next prompt.
    static func reviewedRoute(_ text: String, from source: Source, at now: Moment,
                              heardDuring review: UUID?, visible: UUID?) -> Route {
        let action = route(text, from: source, at: now)
        if action == .stop { return action }
        if let review {
            guard now.approvalPending, review == visible else {
                // A late correction must not withdraw a different card, answer a new question
                // or start another task after the one it referred to has ended.
                return .ignore(note: "speech for an expired approval", hint: "That review ended. Please repeat your request.")
            }
        } else if now.approvalPending {
            if SpokenTurn.approvalAnswer(text) != nil {
                return .ignore(note: "answer outside the active approval", hint: sayYesOrNo)
            }
            if action == .joinDeclining { return .joinAfterAction }
        }
        return action
    }

    static func route(_ text: String, from source: Source, at now: Moment) -> Route {
        let echoCancelled: Bool
        switch source {
        case .typed(let byOwnersHand):
            // Typed, only a text that is all stop stops: "Find the meeting. Cancel that." corrects.
            if now.busy, SpokenTurn.isStop(text, lastSentence: false) { return .stop }
            if now.approvalPending, let yes = SpokenTurn.approvalAnswer(text) {
                if byOwnersHand { return yes ? .approve : .decline }
                return .ignore(note: "typed while Wingsuit asked, not used (not sent by the owner's own Return or click): \(text)",
                               hint: clickToAnswer)
            }
            if now.questionPending { return .answer }
            if now.taskRunning { return now.approvalPending ? .joinDeclining : .join }
            return .start
        case .spoken(let echo), .micOff(let echo):
            echoCancelled = echo
        }
        let turn = SpokenTurn.of(text, taskRunning: now.taskRunning, questionPending: now.questionPending,
                                 approvalPending: now.approvalPending, echoCancelled: echoCancelled,
                                 micOff: source == .micOff(echoCancelled: echoCancelled))
        switch turn {
        case .stop: return .stop
        case .approve: return .approve
        case .decline: return .decline
        case .answer: return .answer
        case .request:
            if now.approvalPending { return echoCancelled ? .joinDeclining : .joinAfterAction }
            return now.taskRunning ? .join : .start
        case .ignore:
            if now.approvalPending {
                if SpokenTurn.approvalAnswer(text) != nil {
                    return .ignore(note: "heard while Wingsuit asked, not used (echo cancellation is off, so only a click or typing answers): \(text)",
                                   hint: echoIsOff)
                }
                return .ignore(note: "heard while Wingsuit asked, not used (not an answer to the question): \(text)", hint: sayYesOrNo)
            }
            return .ignore(note: now.taskRunning ? "heard, not used (noise or unconfirmed speech)" : nil)
        }
    }

    /// Whether the event that sent text from the bar was the owner's own hand: Return or Enter
    /// pressed on the keyboard, or a click, in the bar's panel, just now, not posted by Wingsuit
    /// or any other program, and at least 400 ms after Wingsuit's question appeared. The same
    /// standard as the approval buttons (`NoticeView.guarded`), so a program that types into the
    /// bar, or sets its text and confirms it through Accessibility, cannot answer an approval.
    @MainActor
    static func sentByOwnersHand(_ event: NSEvent?, bar: NSWindow?, askedAt: Date) -> Bool {
        guard let event, let bar, event.window === bar else { return false }
        switch event.type {
        case .keyDown:
            // Return, or Enter on a keypad; a held key repeating is not a decision.
            guard [36, 76].contains(event.keyCode), !event.isARepeat else { return false }
        case .leftMouseDown, .leftMouseUp:
            break
        default:
            return false
        }
        guard let cgEvent = event.cgEvent, !Executor.isOwn(cgEvent), Executor.isFromHardware(cgEvent) else { return false }
        // This key or click itself, made just now and after the question appeared.
        let age = ProcessInfo.processInfo.systemUptime - event.timestamp
        return age >= 0 && age < 2 && Date().addingTimeInterval(-age).timeIntervalSince(askedAt) >= 0.4
    }
}
