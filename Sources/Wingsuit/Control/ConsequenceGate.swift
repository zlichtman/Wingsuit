import AppKit
import WingsuitKernel

/// One policy for input from the planner and the fast model. The executor
/// supplies observations, never a model's claim that an action is safe.
enum ConsequenceGate {
    enum Action: String, Codable, Sendable {
        case launch, click, drag, scroll, type, key, enter

        init?(tool: String) {
            switch tool {
            case "open_app": self = .launch
            case "click": self = .click
            case "drag": self = .drag
            case "scroll": self = .scroll
            case "type_text": self = .type
            case "press_keys": self = .key
            default: return nil
            }
        }
    }

    enum Target: String, Codable, Sendable {
        case navigation, playback, field, search, draft, terminal, send, delete, purchase, permanentDeletion, commit, unknown

        // Opening an empty draft is reversible. Sending it is always reviewed.
        var opensView: Bool { self == .navigation || self == .draft }
    }

    /// Missing metadata alone is not a commitment. A prohibited, stale or
    /// stopped action cannot be overridden by a confirmation.
    enum Evidence: String, Codable, Sendable {
        case verified, reviewablePoint, missing, protectedInput, restricted, disabled, changed, stopped
    }

    enum Decision: String, Codable, Sendable {
        case allow, ask, block
        var replayLabel: String { rawValue }
    }

    /// Keep only the outcome of comparing a verified terminal line with the
    /// request. Never store words, commands, labels, account details or keys.
    struct Input: Codable, Sendable, Equatable {
        let action: Action
        let target: Target
        let evidence: Evidence
        let explicitlyRequested: Bool
        enum Uncertainty: String, Codable, Sendable {
            case container, unidentified, unknownControl, unknownEffect, space, playback
        }
        let uncertainty: Uncertainty?

        /// Safe to display in Chats. Never interpolate the app's label or any owner text.
        var reviewReason: String {
            let subject = switch action {
            case .click: "Click"
            case .drag: "Drag"
            case .enter: "Return"
            case .key: "Shortcut"
            case .launch: "Open app"
            case .type: "Typing"
            case .scroll: "Scroll"
            }
            switch uncertainty {
            case .container: return "Click · Only the surrounding view was identified"
            case .unidentified: return "Click · Couldn’t identify a control here"
            case .unknownControl: return "Click · The control’s effect is unclear"
            case .unknownEffect: return "Click · The model flagged an uncertain outcome"
            case .space: return "Space · Couldn’t verify the focused action"
            case .playback: return subject + " · Couldn’t verify whether this will play or pause"
            case nil: break
            }
            let reason = switch target {
            case .send: "May send or share"
            case .delete: "May delete"
            case .permanentDeletion: "Permanent deletion · click required"
            case .commit: "May submit or confirm"
            case .terminal: "Confirm terminal input"
            default: "Couldn’t verify the effect"
            }
            return subject + " · " + reason
        }

        var replayLabel: String { [action.rawValue, target.rawValue, evidence.rawValue].joined(separator: ".") }

        /// Preview can rehearse a real commitment and a correction during
        /// review. Unidentified synthetic controls pose no actual risk.
        var reviewsInPreview: Bool {
            switch target {
            case .send, .delete, .commit, .terminal: true
            default: false
            }
        }

        init(_ action: Action, target: Target, evidence: Evidence = .verified,
             ownerWords: String = "", line: String? = nil, requestedCommand: String? = nil,
             uncertainty: Uncertainty? = nil) {
            self.uncertainty = uncertainty
            self.action = action
            self.target = target
            self.evidence = evidence
            if action == .enter, target == .terminal, evidence == .verified, let line,
               Executor.said(line, in: ownerWords) {
                let exact = ownerWords.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(line.utf8)
                explicitlyRequested = exact || requestedCommand?.utf8.elementsEqual(line.utf8) == true
            } else {
                explicitlyRequested = false
            }
        }
    }

    static func decide(_ input: Input) -> Decision {
        switch input.evidence {
        case .stopped, .changed, .restricted, .protectedInput, .disabled: return .block
        case .missing, .verified, .reviewablePoint: break
        }
        // Treat ordinary text like any other non-committing input. Each
        // Return, including a line break in type_text, has its own decision.
        if input.action == .scroll || (input.action == .type && input.target == .terminal) { return .allow }
        switch input.target {
        case .purchase: return .block
        case .permanentDeletion:
            return input.action == .click && input.evidence == .reviewablePoint ? .ask : .block
        case .delete, .send, .commit: return .ask
        case .terminal:
            return input.action == .enter && input.evidence == .verified && input.explicitlyRequested ? .allow : .ask
        case .unknown, .playback, .field, .search, .navigation, .draft:
            // A missing label on an unchanged target is not evidence of a commit.
            return .allow
        }
    }

    static func terminal(line: String?, ownerWords: String, shortcut: String?,
                         requestedCommand: String?, verified: Bool) -> Input {
        Input(shortcut == nil ? .enter : .key, target: .terminal,
              evidence: verified && line != nil ? .verified : .missing,
              ownerWords: ownerWords, line: line, requestedCommand: requestedCommand)
    }

    static func typing(_ facts: Executor.FocusFacts?, ownerWords: String = "") -> Input {
        // A non-nil writer has already resolved a specific writable editor.
        guard let facts else { return Input(.type, target: .field, ownerWords: ownerWords) }
        if facts.secret { return Input(.type, target: .field, evidence: .protectedInput) }
        if facts.chain.first?.readOnly == true || facts.chain.contains(where: { $0.protected }) {
            return Input(.type, target: .field, evidence: .disabled)
        }
        if facts.readable && facts.takesText { return Input(.type, target: .field, ownerWords: ownerWords) }
        // A web view may expose only its container even when the caret is active.
        // A concrete non-editable control is different: letters can activate it.
        if let role = facts.role,
           (facts.inWebArea && !Executor.Element.containerRoles.contains(role)) ||
           ["AXStaticText", "AXParagraph", "AXButton", "AXLink", "AXMenuItem"].contains(role) {
            return Input(.type, target: .unknown, evidence: .restricted)
        }
        return Input(.type, target: .unknown, evidence: .missing, ownerWords: ownerWords)
    }

    /// A proposed effect can raise the required review level, never authorize
    /// a click. Only the executor can supply structural evidence from AX.
    enum Effect: String, CaseIterable, Sendable {
        case navigation, filter, play, pause, submit, send, delete, purchase, permanentDeletion = "permanent_deletion", unknown
    }

    enum Structure: Equatable, Sendable {
        case unspecified, searchReset, tab, webLink, defaultButton, pressButton
    }

    /// Conventional control captions only, shared with actual application menu shortcuts.
    /// These are never matched against the owner's instructions.
    static let playbackTitles: Set<String> = ["play", "pause", "play/pause", "play or pause", "play / pause"]

    /// A menu can add an ellipsis when the command opens a window. Match
    /// the complete caption for both the control and its shortcut.
    static let draftTitles = Set([
        "new message", "new email", "new mail message", "new draft", "compose", "compose message",
        "compose new message", "compose email"
    ].flatMap { [$0, $0 + "…", $0 + "..."] })

    static func permitsPlaybackBinding(_ context: Executor.FocusContext) -> Bool {
        context.known && !context.inCompose && !context.isSearch && context.activation == nil &&
            ["AXScrollArea", "AXWebArea", "AXWindow"].contains(context.role ?? "")
    }

    /// The desired direction can only narrow an otherwise permitted action.
    /// A generic toggle is not proof of which state will follow.
    static func playback(_ input: Input, effect: String?, title: String?) -> Input {
        guard let effect, effect == Effect.play.rawValue || effect == Effect.pause.rawValue,
              decide(input) == .allow else { return input }
        let offered = title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard input.target == .playback, offered == "play" || offered == "pause" else {
            return Input(input.action, target: .unknown, evidence: .missing, uncertainty: .playback)
        }
        return offered == effect ? input : Input(input.action, target: .playback, evidence: .changed)
    }

    static func playbackConflict(_ input: Input, effect: String?) -> String? {
        guard input.target == .playback, input.evidence == .changed, let effect else { return nil }
        let offered = effect == "pause" ? "Play" : "Pause"
        return "Not done: playback control offers \(offered), but the requested effect is \(effect). No input posted. Recheck the current item and playback state before continuing."
    }


    static func combined(_ observed: Target, effect: String?) -> Target {
        guard let effect else { return observed }
        let proposed = Effect(rawValue: effect) ?? .unknown
        if observed == .purchase || observed == .permanentDeletion { return observed }
        if proposed == .purchase { return .purchase }
        if proposed == .permanentDeletion { return .permanentDeletion }
        if observed == .delete || observed == .send || observed == .commit { return observed }
        switch proposed {
        case .send: return .send
        case .submit: return .commit
        case .delete: return .delete
        case .play, .pause: return observed == .playback ? .playback : .unknown
        case .unknown: return .unknown
        default: return observed
        }
    }

    /// The role and AX relationships describe the actual control. Button
    /// labels can warn of a commitment, but arbitrary words never prove safety.
    static func target(role: String, label: String, structure: Structure = .unspecified) -> Target {
        if role == "AXSearchField" { return .search }
        if TextEvidence.textRoles.contains(role) { return .field }
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        func says(_ verbs: [String]) -> Bool {
            let text = " " + words + " "
            return verbs.contains { text.contains(" " + $0 + " ") }
        }
        if says(["empty trash", "delete permanently", "permanently delete", "delete immediately", "erase"]) {
            return .permanentDeletion
        }
        if says(["buy", "pay", "purchase", "place order", "place your order", "complete order",
                 "confirm payment", "subscribe"]) { return .purchase }
        let searchReset = structure == .searchReset && role == "AXButton"
        if says(["delete", "trash"]) || (!searchReset && says(["remove"])) { return .delete }
        if says(["send", "submit", "post", "publish", "tweet", "reply", "share"]) { return .send }
        if says(["order", "checkout", "check out", "transfer", "install", "sign up", "book", "apply", "accept",
                 "confirm", "log out", "sign out", "unsubscribe"]) { return .commit }
        if role == "AXButton", says(["subscription"]) ||
            label.range(of: #"\p{Sc}\s*[0-9]|[0-9]\s*\p{Sc}"#, options: .regularExpression) != nil { return .commit }
        if structure == .defaultButton { return .commit }
        if structure == .pressButton && role == "AXButton" &&
            playbackTitles.contains(label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            return .playback
        }
        if searchReset || (role == "AXButton" && structure == .tab) { return .navigation }
        if role == "AXLink" && structure == .webLink { return .navigation }
        if ["AXRow", "AXCell", "AXList", "AXTable", "AXScrollBar", "AXDisclosureTriangle", "AXMenuButton",
            "AXPopUpButton", "AXOutline", "AXTabGroup", "AXRadioButton", "AXMenuBarItem"].contains(role) { return .navigation }
        // Exact captions help identify navigation in the activity log.
        guard ["AXButton", "AXLink", "AXMenuItem"].contains(role) else { return .unknown }
        let caption = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if draftTitles.contains(caption) { return .draft }
        switch caption {
        case "search", "find", "next", "previous", "back", "forward", "home", "library",
             "today", "day", "week", "month", "year", "new tab", "new window", "show sidebar", "hide sidebar":
            return .navigation
        default: return .unknown
        }
    }

    static func click(_ element: Executor.Element?, ownerWords: String = "", effect: String? = nil,
                      canReviewPoint: Bool = false) -> Input {
        let target = combined(element?.gateTarget ?? .unknown, effect: effect)
        let evidence: Evidence
        if element?.protectedInput == true { evidence = .protectedInput }
        else if element?.enabled == false { evidence = .disabled }
        else if target == .permanentDeletion && canReviewPoint { evidence = .reviewablePoint }
        else if element == nil || target == .unknown || (target == .playback && element?.enabled != true) { evidence = .missing }
        else { evidence = .verified }
        let uncertainty: Input.Uncertainty?
        if target != .unknown { uncertainty = nil }
        else if element == nil { uncertainty = .unidentified }
        else if element?.isContainer == true { uncertainty = .container }
        else if element?.gateTarget == .unknown { uncertainty = .unknownControl }
        else { uncertainty = .unknownEffect }
        let input = Input(.click, target: target, evidence: evidence, ownerWords: ownerWords, uncertainty: uncertainty)
        return playback(input, effect: effect, title: element?.label)
    }

    static func drag(from source: Executor.Element?, to destination: Executor.Element?, ownerWords: String = "") -> Input {
        let ends = [source?.gateTarget ?? .unknown, destination?.gateTarget ?? .unknown]
        let risk = [Target.permanentDeletion, .purchase, .delete, .send, .commit, .unknown, .playback]
        let target = risk.first(where: ends.contains) ?? .navigation
        let evidence: Evidence
        if source?.protectedInput == true || destination?.protectedInput == true { evidence = .protectedInput }
        else if source?.enabled == false || destination?.enabled == false { evidence = .disabled }
        else { evidence = target == .unknown ? .missing : .verified }
        return Input(.drag, target: target, evidence: evidence, ownerWords: ownerWords)
    }

    /// Return can activate the focused or default button as well as commit
    /// a field. Missing focus context never implies that it is a search.
    static func enter(_ context: Executor.FocusContext, terminal: Bool, messaging: Bool,
                      command: Bool = false) -> Input {
        if terminal { return Input(.enter, target: .terminal, evidence: .missing) }
        if let activation = context.activation, activation == .purchase || activation == .permanentDeletion {
            return Input(.enter, target: activation)
        }
        if command { return Input(.enter, target: .send) }
        if let activation = context.activation, activation != .unknown { return Input(.enter, target: activation) }
        if context.inCompose || messaging { return Input(.enter, target: .send) }
        guard context.known else { return Input(.enter, target: .unknown, evidence: .missing) }
        if context.isSearch { return Input(.enter, target: .search) }
        if context.role == "AXTextField" || context.role == "AXTextArea" { return Input(.enter, target: .field) }
        return Input(.enter, target: .unknown, evidence: .missing)
    }

    /// Proposed commitments can raise risk even when there is no focused AX control.
    /// Never replace an observed commitment or a terminal readback with a weaker hint.
    static func keyEffect(_ input: Input, effect: String?) -> Input {
        let target = combined(input.target, effect: effect)
        guard target != input.target else { return input }
        switch target {
        case .send, .delete, .commit, .purchase, .permanentDeletion:
            return Input(input.action, target: target, evidence: input.evidence)
        default: return input
        }
    }

    static func shortcut(_ name: String, flags: CGEventFlags, browser: Bool = false, canQuit: Bool = false,
                         editor: Bool = false, draft: Bool = false, activation: Target? = nil) -> Input {
        // Closing a window with several tabs, or every window, can take
        // unrelated work with it. Task cleanup posts only a proven single ⌘W.
        if name == "w", flags.contains(.maskCommand), flags.contains(.maskShift) || flags.contains(.maskAlternate) {
            return Input(.key, target: .navigation, evidence: .restricted)
        }
        if flags == .maskCommand, name == "q", !canQuit { return Input(.key, target: .commit) }
        if flags == .maskCommand, name == "a", editor { return Input(.key, target: .field) }
        if flags == .maskCommand, name == "n", draft { return Input(.key, target: .draft) }
        if ["delete", "forwarddelete", "backspace"].contains(name) {
            return Input(.key, target: .delete)
        }
        if ["space", "enter", "return"].contains(name), let activation {
            if activation == .purchase || activation == .permanentDeletion { return Input(.key, target: activation) }
            if flags.isEmpty, activation != .unknown, activation != .playback || name == "space" {
                return Input(.key, target: activation)
            }
        }
        let navigation: Bool
        if flags.isEmpty {
            navigation = ["tab", "escape", "esc", "left", "right", "up", "down", "home", "end", "pageup", "pagedown"].contains(name)
        } else if name == "tab", flags == .maskShift || flags == .maskControl || flags == [.maskControl, .maskShift] {
            navigation = true
        } else if flags == .maskCommand {
            navigation = ["t", "f", "l", "w", "space"].contains(name) || (name == "q" && canQuit)
                || (browser && ["r", "[", "]", "=", "-", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(name))
        } else {
            navigation = browser && flags == [.maskCommand, .maskShift] && ["t", "[", "]"].contains(name)
        }
        return navigation ? Input(.key, target: .navigation) : Input(.key, target: .unknown, evidence: .missing,
            uncertainty: name == "space" && flags.isEmpty ? .space : nil)
    }
}
