import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// All field contents stay local to the insertion attempt. Nothing here is logged.
struct FieldEdit {
    let before: String
    let selection: NSRange
    let expected: String

    init?(before: String, selection: NSRange, inserting text: String) {
        guard selection.location >= 0, selection.length >= 0,
              selection.location <= before.utf16.count,
              selection.length <= before.utf16.count - selection.location,
              let range = Range(selection, in: before),
              NSRange(range, in: before) == selection,
              before.indices.contains(range.lowerBound) || range.lowerBound == before.endIndex,
              before.indices.contains(range.upperBound) || range.upperBound == before.endIndex
        else { return nil }
        self.before = before
        self.selection = selection
        self.expected = before.replacingCharacters(in: range, with: text)
    }

    func matches(_ value: String?) -> Bool {
        guard let value else { return false }
        // An unchanged selection or an unsolicited completion can start with the requested
        // text. Only the complete expected field, including both original sides, verifies.
        return Self.plainLines(value) == Self.plainLines(expected)
    }

    /// Text with every kind of line break as one "\n", and a no-break space as a space: editors
    /// store a new line typed with Shift-Return as a line separator, some keep CRLF or CR, and
    /// web editors keep a run of spaces as no-break spaces.
    static func plainLines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }
}

/// What one element tells Accessibility about whether it takes typed text: which of the
/// attributes that show it are there, and whether they can be set. Never any of its text. The one
/// test for "a place to type", used by the writer (`FocusedWriter`) and by the key-by-key fallback
/// (`Executor.focusFacts`) alike, in every app: native fields, and editors in web pages and mail
/// (WebKit and Chromium name the editor around a caret as its AXEditableAncestor, and a web
/// area whose whole document is editable lets its value be set).
struct TextEvidence: Equatable {
    var role: String?
    var subrole: String?
    /// AXSelectedTextRange, AXSelectedText and AXValue can be set.
    var rangeSettable = false
    var selectedTextSettable = false
    var valueSettable = false
    /// AXEditableAncestor and AXHighestEditableAncestor name an element: this one is in an editor.
    var editableAncestor = false
    var highestEditableAncestor = false
    /// AXInsertionPointLineNumber gives a line: there is a caret to type at.
    var insertionPoint = false
    /// AXEditable and AXContentEditable, where the element gives them.
    var editable: Bool?
    var contentEditable: Bool?
    var enabled: Bool?
    var explicitlyReadOnly = false
    var protectedContent = false
    /// Which of those attributes the element lists, for the diagnostic line only.
    var listed: [String] = []

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// Roles whose value is text, so a value that can be set there means typing: text boxes, an
    /// editable document (a web area) and the parts of one. Anywhere else a value that can be set
    /// is a slider's position, a box's tick, or the state of a web grid, cell, list or menu item
    /// (WebKit lets those be set whenever the page does not mark them read-only, and letters
    /// there are the page's shortcuts): it says nothing about typing. An allow-list, so a role
    /// not thought of is never typed into on its value alone.
    static let valueIsText: Set<String> = textRoles.union(["AXWebArea", "AXGroup", "AXStaticText", "AXParagraph"])
    /// The attributes read, in the order the diagnostic line gives them.
    static let attributes = [kAXSelectedTextRangeAttribute as String, kAXSelectedTextAttribute as String, kAXValueAttribute as String,
                             "AXEditableAncestor", "AXHighestEditableAncestor", kAXInsertionPointLineNumberAttribute as String,
                             "AXEditable", "AXContentEditable"]

    /// The element says it is not editable.
    var protected: Bool {
        enabled == false || explicitlyReadOnly || protectedContent || subrole == kAXSecureTextFieldSubrole as String
    }

    var readOnly: Bool { protected || editable == false || contentEditable == false }

    /// Select All should be local to a real text control with writable text and a movable
    /// selection. A selected row, document viewer or generic web area is insufficient.
    var canSelectAll: Bool {
        Self.textRoles.contains(role ?? "") && !readOnly && rangeSettable &&
            (selectedTextSettable || valueSettable || editable == true || contentEditable == true)
    }

    /// The element takes typed text: a caret or selection that can be moved or replaced, a
    /// value that can be set (where the value is text), a place inside an editor, a caret line,
    /// or an editable mark.
    var takesText: Bool {
        guard !readOnly else { return false }
        let textValue = valueSettable && Self.valueIsText.contains(role ?? "")
        return rangeSettable || selectedTextSettable || textValue || editableAncestor || highestEditableAncestor
            || insertionPoint || editable == true || contentEditable == true
    }

    /// Reads it from an element, giving it 50 ms for each question. `listing` also asks which
    /// attributes it lists, for the diagnostic line (one more question).
    static func read(_ element: AXUIElement, listing: Bool = false) -> TextEvidence {
        AXUIElementSetMessagingTimeout(element, 0.05)
        func copy(_ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        func settable(_ name: String) -> Bool {
            var yes = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, name as CFString, &yes) == .success && yes.boolValue
        }
        func names(anElement value: CFTypeRef?) -> Bool { value.map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false }
        var evidence = TextEvidence()
        evidence.role = copy(kAXRoleAttribute) as? String
        evidence.subrole = copy(kAXSubroleAttribute) as? String
        evidence.rangeSettable = settable(kAXSelectedTextRangeAttribute)
        evidence.selectedTextSettable = settable(kAXSelectedTextAttribute)
        evidence.valueSettable = settable(kAXValueAttribute)
        evidence.editableAncestor = names(anElement: copy("AXEditableAncestor"))
        evidence.highestEditableAncestor = names(anElement: copy("AXHighestEditableAncestor"))
        evidence.insertionPoint = copy(kAXInsertionPointLineNumberAttribute) is NSNumber
        evidence.editable = copy("AXEditable") as? Bool
        evidence.contentEditable = copy("AXContentEditable") as? Bool
        evidence.enabled = copy(kAXEnabledAttribute) as? Bool
        evidence.explicitlyReadOnly = copy("AXReadOnly") as? Bool == true
        evidence.protectedContent = copy("AXProtectedContent") as? Bool == true
        if listing {
            var listed: CFArray?
            if AXUIElementCopyAttributeNames(element, &listed) == .success, let listed = listed as? [String] {
                evidence.listed = attributes.filter(listed.contains)
            }
        }
        return evidence
    }

    /// "AXWebArea" or "AXGroup/AXDocument": its role, and its subrole when it has one.
    var name: String { (role ?? "no role") + (subrole.map { "/" + $0 } ?? "") }

    /// Which of the attributes it has and which can be set ("AXValue settable,
    /// AXEditableAncestor, AXEditable false"), or "none". Never a value of any of them.
    var described: String {
        var parts: [String] = []
        let settable = [kAXSelectedTextRangeAttribute as String: rangeSettable, kAXSelectedTextAttribute as String: selectedTextSettable,
                        kAXValueAttribute as String: valueSettable]
        let present = ["AXEditableAncestor": editableAncestor, "AXHighestEditableAncestor": highestEditableAncestor,
                       kAXInsertionPointLineNumberAttribute as String: insertionPoint]
        let marks: [String: Bool?] = ["AXEditable": editable, "AXContentEditable": contentEditable]
        for attribute in Self.attributes {
            if let mark = marks[attribute] {
                if let mark { parts.append("\(attribute) \(mark)") } else if listed.contains(attribute) { parts.append(attribute) }
            } else if settable[attribute] == true {
                parts.append("\(attribute) settable")
            } else if present[attribute] == true {
                parts.append(attribute)
            } else if listed.contains(attribute) {
                parts.append(attribute + (present[attribute] == false ? " empty" : ""))
            }
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ", ")
    }
}

/// Resolve the field from accessibility evidence. Names and labels never authorize an edit.
enum EditorKind: Equatable {
    case singleLine, multiline, richText

    var rich: Bool { self == .richText }

    /// What kind of editor an element of the focus chain is, from what it says about taking text
    /// (`TextEvidence`), or nil when it is none.
    static func resolve(role: String, evidence: TextEvidence, focused: Bool, protected: Bool,
                        sameProcess: Bool, attachedToFrontWindow: Bool) -> Self? {
        guard focused, !protected, !evidence.readOnly else { return nil }
        let editor = evidence.takesText
        switch role {
        case "AXGroup", "AXWebArea":
            return attachedToFrontWindow && editor ? .richText : nil
        case "AXTextArea" where !sameProcess || evidence.contentEditable == true:
            return attachedToFrontWindow && editor ? .richText : nil
        case "AXTextArea":
            return editor ? .multiline : nil
        case "AXTextField", "AXComboBox", "AXSearchField":
            return sameProcess && editor ? .singleLine : nil
        default: return nil
        }
    }

    /// A WebKit caret can be an opaque marker instead of a numeric offset.
    /// Require an exact insertion with the original text intact on both sides.
    static func inserted(_ text: String, before: String, after: String) -> Bool {
        let old = Array(FieldEdit.plainLines(before).utf16), new = Array(FieldEdit.plainLines(after).utf16)
        let addition = Array(FieldEdit.plainLines(text).utf16)
        guard !addition.isEmpty, new.count == old.count + addition.count else { return false }
        var start = 0
        while start < old.count && old[start] == new[start] { start += 1 }
        // Shared prefixes may shift the first visible difference inside the inserted run.
        var lower = old.count
        while lower > 0 && old[lower - 1] == new[lower - 1 + addition.count] { lower -= 1 }
        guard lower <= start else { return false }
        return new[lower..<(start + addition.count)].contains(addition)
    }
}

@MainActor
struct FocusedWriter {
    let field: AXUIElement
    private let pid: pid_t
    private let role: String
    private let window: AXUIElement?
    let kind: EditorKind

    /// A refusal must survive resolution. Only an unrecognised editor may try the keyboard
    /// fallback and its own independent checks.
    enum Resolution {
        case writer(FocusedWriter)
        case blocked
        case unknown
    }

    static func resolve(_ focused: AXUIElement) -> Resolution {
        guard !protected(focused) else { return .blocked }
        guard let front = NSWorkspace.shared.frontmostApplication else { return .blocked }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.05)
        let activeWindow = Self.element(app, kAXFocusedWindowAttribute)
        // The editor around the caret, when the app names it (WebKit and Chromium do): the walk
        // starts there, so a whole message body is written and read back, never one paragraph
        // of it. Otherwise a caret can belong to a paragraph inside a rich editor, and the walk
        // goes up from it. Follow only the focus chain and require the foreground window for
        // every helper process.
        let editingHost = Self.element(focused, "AXEditableAncestor")
        var node = editingHost ?? focused
        for _ in 0..<7 {
            guard let role = Self.read(node, kAXRoleAttribute) as? String,
                  let owner = Self.owner(node) else { return .unknown }
            guard owner != getpid(), !Self.protected(node) else { return .blocked }
            let sameProcess = owner == front.processIdentifier
            let attached = activeWindow.map { Self.attached(node, to: $0, pid: front.processIdentifier) } == true
            guard sameProcess || attached else { return .blocked }
            if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea", "AXGroup"].contains(role) {
                let host = editingHost.map { CFEqual($0, node) } == true
                let focus = Self.read(node, kAXFocusedAttribute) as? Bool
                // The same test as the key-by-key fallback's; the editor around the caret is one.
                var evidence = TextEvidence.read(node)
                if host { evidence.editableAncestor = true }
                guard !evidence.readOnly else { return .blocked }
                // A part of an editor further up (a paragraph of a message body) is not the
                // editor: the walk goes on to the editor itself.
                if evidence.editableAncestor, !host, let outer = Self.element(node, "AXEditableAncestor"), !CFEqual(outer, node) {
                    node = outer
                    continue
                }
                let candidate = EditorKind.resolve(role: role, evidence: evidence,
                    focused: CFEqual(node, focused) ? focus != false : (focus == true || (host && focus == nil)),
                    protected: false, sameProcess: sameProcess, attachedToFrontWindow: attached)
                if let candidate {
                    guard Secrets.field(Executor.fieldWords(node)) == nil else { return .blocked }
                    return .writer(FocusedWriter(field: node, pid: front.processIdentifier, role: role,
                                                 window: candidate.rich ? activeWindow : nil, kind: candidate))
                }
            }
            guard ["AXStaticText", "AXGroup", "AXParagraph"].contains(role),
                  let parent = Self.element(node, kAXParentAttribute) else { return .unknown }
            node = parent
        }
        return .unknown
    }

    private static func owner(_ field: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    static func protected(_ element: AXUIElement) -> Bool {
        read(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole as String ||
        read(element, kAXEnabledAttribute) as? Bool == false ||
        read(element, "AXReadOnly") as? Bool == true ||
        read(element, "AXProtectedContent") as? Bool == true ||
        read(element, "AXEditable") as? Bool == false ||
        read(element, "AXContentEditable") as? Bool == false
    }

    private static func read(_ field: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ field: AXUIElement, _ key: String) -> AXUIElement? {
        guard let result = read(field, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let item = result as! AXUIElement
        AXUIElementSetMessagingTimeout(item, 0.05)
        return item
    }

    /// An out-of-process editor must belong to the exact focused host window.
    private static func attached(_ field: AXUIElement, to window: AXUIElement, pid: pid_t) -> Bool {
        guard owner(window) == pid else { return false }
        if let direct = element(field, kAXWindowAttribute) { return CFEqual(direct, window) }
        var node = field
        for _ in 0..<12 {
            guard let parent = element(node, kAXParentAttribute) else { break }
            if CFEqual(parent, window) { return true }
            node = parent
        }
        return false
    }

    /// Unlike an arbitrary same-process text field, a search destination must stay attached
    /// to the exact active window that contained it at the click.
    static func searchWindow(of field: AXUIElement, pid: pid_t) -> Executor.ControlIdentity? {
        guard pid > 0, owner(field) == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let active = element(app, kAXFocusedWindowAttribute), attached(field, to: active, pid: pid) else { return nil }
        return Executor.ControlIdentity(active)
    }

    func matchesSearch(_ expected: Executor.SearchTarget) -> Bool {
        guard Executor.SearchTarget.isSearch(role: role, subrole: Self.read(field, kAXSubroleAttribute) as? String)
        else { return false }
        let current = Executor.SearchTarget(field: Executor.ControlIdentity(field), pid: pid,
                                             window: Self.searchWindow(of: field, pid: pid))
        return expected.accepts(current, enabled: Self.read(field, kAXEnabledAttribute) as? Bool, kind: kind)
            && stillFocused()
    }

    func stillFocused(quick: Bool = false) -> Bool {
        guard !Task.isCancelled, !IsSecureEventInputEnabled(), !NSApp.isActive, NSApp.keyWindow == nil,
              pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let current = Executor.focusedElement() else { return false }
        if quick && window == nil && CFEqual(current, field) {
            return !Self.protected(current)
        }
        if let window {
            guard case let .writer(editor) = Self.resolve(current), editor.kind == kind, CFEqual(editor.field, field),
                  let active = editor.window, CFEqual(window, active) else { return false }
            return true
        }
        return CFEqual(current, field) && !Self.protected(current) &&
            Self.read(current, kAXRoleAttribute) as? String == role
    }

    private func parameter(_ name: String, _ argument: CFTypeRef) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(field, name as CFString, argument, &result) == .success
        else { return nil }
        return result
    }

    private var value: String? {
        if kind.rich {
            // WebKit often exposes text through a range while AXValue is nil or a URL.
            if let count = Self.read(field, kAXNumberOfCharactersAttribute) as? Int, (0...250_000).contains(count) {
                var range = CFRange(location: 0, length: count)
                if let ax = AXValueCreate(.cfRange, &range),
                   let text = parameter(kAXStringForRangeParameterizedAttribute, ax) as? String { return text }
            }
            if let start = Self.read(field, "AXStartTextMarker"), let end = Self.read(field, "AXEndTextMarker"),
               let range = parameter("AXTextMarkerRangeForUnorderedTextMarkers", [start, end] as CFArray),
               let text = parameter("AXStringForTextMarkerRange", range) as? String { return text }
        }
        return Self.read(field, kAXValueAttribute) as? String
    }

    func canSelectAll() -> Bool {
        guard let current = Executor.focusedElement(), CFEqual(current, field),
              let app = NSWorkspace.shared.frontmostApplication, pid == app.processIdentifier,
              let active = Self.element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              Self.attached(field, to: active, pid: pid), TextEvidence.read(field).canSelectAll,
              Self.selection(of: field) != nil else { return false }
        return stillFocused()
    }

    private func selection() -> NSRange? { Self.selection(of: field) }

    static func selection(of field: AXUIElement) -> NSRange? {
        guard let raw = Self.read(field, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// The result when typing key by key stopped part way, from how far it got: "Unverified:
    /// Typed 12 of 40 characters, then the owner took over. Inspect …". `StepReport` reads it as
    /// interrupted when the executor says so, else as unverified.
    static func cutShort(_ how: String) -> String {
        "Unverified: \(how) Inspect the field for partial text before continuing."
    }

    /// Types the text key by key where the editor gives Wingsuit nothing to check it against.
    private func unchecked(_ text: String, sendKeys: () async -> String?) async -> String {
        if let how = await sendKeys() { return Self.cutShort(how) }
        return "Unverified: typed \(text.count) characters key by key; the editor does not show its text to Wingsuit, so "
            + "it could not be checked. Look at the next picture before typing any of it again."
    }

    /// Accessibility provides evidence only. The actual edit always uses keys once.
    func insert(_ text: String, current: () -> Bool, sendKeys: () async -> String?) async -> String {
        let interrupted = "Unverified: input changed while writing. Inspect the field for partial text before continuing."
        let stale = "Not done: the field or selection changed. Focus the intended editor and look again."
        guard current(), stillFocused() else { return stale }
        let multiline = text.contains("\n")
        if multiline && kind == .singleLine {
            return "Not done: this is a single-line field. Focus a multiline editor first."
        }
        // An editor that does not show its text, or where its caret is, cannot be written
        // directly or checked. It is typed into key by key like any field Wingsuit cannot
        // identify, and the result says plainly that the text could not be checked.
        guard let before = value else { return await unchecked(text, sendKeys: sendKeys) }
        let range = selection()
        let marker = kind.rich && range == nil ? Self.read(field, "AXSelectedTextMarkerRange") : nil
        if kind.rich && range == nil && marker == nil { return await unchecked(text, sendKeys: sendKeys) }
        let edit: FieldEdit?
        if let range {
            guard let exact = FieldEdit(before: before, selection: range, inserting: text) else { return stale }
            edit = exact
        } else if before.isEmpty && !kind.rich {
            edit = FieldEdit(before: before, selection: NSRange(location: 0, length: 0), inserting: text)
        } else {
            // With an opaque caret we can verify a pure insertion. Never replace a selection the
            // editor reports. One that reports nothing about its caret is typed into unchecked,
            // like one that hides its text.
            guard let marker, let selected = parameter("AXStringForTextMarkerRange", marker) as? String else {
                return await unchecked(text, sendKeys: sendKeys)
            }
            guard selected.isEmpty else {
                return "Not done: some text is selected and typing would replace it. Place the caret in the intended editor."
            }
            edit = nil
        }
        if let edit, edit.before == edit.expected { return "Verified: the selected text already matches." }
        func unchanged() -> Bool {
            guard current(), stillFocused(), value == before, selection() == range else { return false }
            guard let marker else { return true }
            guard let latest = Self.read(field, "AXSelectedTextMarkerRange") else { return false }
            return CFEqual(marker, latest)
        }

        guard unchanged() else { return stale }
        if let how = await sendKeys() { return Self.cutShort(how) }
        for delay in [0, 40, 90, 170] {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard current(), stillFocused() else { return interrupted }
            guard let after = value else { continue }
            if edit?.matches(after) ?? EditorKind.inserted(text, before: before, after: after) {
                return "Verified: inserted \(text.count) characters in the focused field."
            }
        }
        return "Unverified: the field did not match the expected edit. Inspect it for missing or partial text. Do not repeat the whole write."
    }
}
