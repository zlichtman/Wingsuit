import AppKit
import ApplicationServices
import Carbon.HIToolbox
import WingsuitKernel

@MainActor
enum AskBefore {
    /// A matching filename says nothing about reversibility or which copy is selected.
    /// Every consequential click is reviewed, even if the owner named a file verbatim.
    static func click(_ element: Executor.Element?, in app: String, target: ConsequenceGate.Target? = nil,
                      right: Bool = false) -> Approval {
        let action = right ? "Right-click" : "Click"
        let generic = element.map { $0.gateTarget == .unknown && ($0.isContainer || $0.label.isEmpty) } ?? true
        let subject = generic ? "here" : (element?.description ?? "here")
        let question = "\(action) \(subject) in \(app)?"
        if target == .permanentDeletion {
            return Approval(question: "\(question) This deletion may be permanent.",
                            verb: "Delete", kind: .permanentDeletion)
        }
        if let target, target != element?.gateTarget {
            switch target {
            case .send: return Approval(question: question + " This may send or publish.", verb: "Send", kind: .sending)
            case .commit: return Approval(question: question + " This may submit a form.", verb: "Submit", kind: .sending)
            case .delete: return Approval(question: question + " This may delete something.", verb: "Delete", kind: .deleting)
            default: break
            }
        }
        guard let element, !generic else {
            return Approval(question: "I can’t identify this control in \(app). \(action) here once?",
                            verb: right ? "Right-click" : "Click Once")
        }
        return Approval(question: question, verb: element.approvalVerb, kind: element.approvalKind)
    }

    static func enter(_ input: ConsequenceGate.Input, in app: String, web: Bool, command: Bool = false) -> Approval {
        switch input.target {
        case .terminal:
            return Approval(question: "Press Return in \(app)? It runs whatever is typed there.", verb: "Press Return", kind: .terminal)
        case .delete:
            return Approval(question: "Press Return in \(app)? It may delete the selection.", verb: "Press Return", kind: .deleting)
        default:
            if command {
                return Approval(question: "Press Command-Return in \(app)? It usually sends.", verb: "Press ⌘Return", kind: .sending)
            }
            let risk = web ? "It may submit the form." : "It may send or confirm an action."
            return Approval(question: "Press Return in \(app)? \(risk)", verb: "Press Return", kind: .sending)
        }
    }

    static func shortcut(_ parts: [String], in app: String, target: ConsequenceGate.Target) -> Approval {
        let symbols = ["cmd": "⌘", "command": "⌘", "shift": "⇧", "ctrl": "⌃", "control": "⌃", "opt": "⌥", "alt": "⌥", "option": "⌥"]
        let chord = parts.map { symbols[$0] ?? ($0 == "space" ? "Space" : $0.uppercased()) }.joined()
        let kind: Approval.Kind = target == .delete ? .deleting : target == .send ? .sending : .other
        return Approval(question: "Use \(chord) in \(app)?", verb: "Press once", kind: kind)
    }

    private static let draftNames = ConsequenceGate.draftTitles

    /// A visible, uniquely labelled button is a route the planner can inspect on its next turn.
    /// Never infer a shortcut's meaning from a bundle ID, a partial label or the owner's words.
    static func draftButton(in marks: [Executor.Mark]) -> Executor.Mark? {
        let matches = marks.filter {
            $0.role == "button" && draftNames.contains($0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// AX uses zero for Command alone and the NoCommand bit for a plain key.
    static let noCommand = 1 << 3

    struct MenuBinding: Equatable {
        let title: String
        let character: String
        let modifiers: Int?
        let virtualKey: Int?
        let enabled: Bool
    }

    static func draftBinding(in items: [MenuBinding], key: UInt16, layoutMatches: Bool) -> Int? {
        guard key == UInt16(kVK_ANSI_N) else { return nil }
        return menuBinding(in: items, key: key, character: "n", layoutMatches: layoutMatches, titles: draftNames)
    }

    static func menuBinding(in items: [MenuBinding], key: UInt16, character: String,
                            layoutMatches: Bool, titles: Set<String>, modifiers: Int = 0) -> Int? {
        guard layoutMatches else { return nil }
        let candidates = items.indices.filter {
            let binding = items[$0]
            return (binding.character.lowercased() == character || binding.virtualKey == Int(key))
                && (binding.modifiers == modifiers || binding.modifiers == nil)
        }
        guard candidates.count == 1, let index = candidates.first else { return nil }
        let item = items[index]
        // Some menus expose the physical key alone. For New Message only,
        // require that exact key plus the independently verified layout.
        let physicalDraft = item.character.isEmpty && key == UInt16(kVK_ANSI_N) &&
            item.virtualKey == Int(key) && character == "n" && modifiers == 0 && titles == draftNames
        guard item.enabled, item.modifiers == modifiers, item.character.lowercased() == character || physicalDraft,
              item.virtualKey == nil || item.virtualKey == Int(key),
              titles.contains(item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else { return nil }
        return index
    }

    /// Resolve the physical key in the active keyboard layout without posting an event.
    private static func layoutMatches(_ key: UInt16, _ character: String) -> Bool {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let bytes = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return false }
        let data = Unmanaged<CFData>.fromOpaque(bytes).takeUnretainedValue()
        guard let layout = CFDataGetBytePtr(data), CFDataGetLength(data) > 0 else { return false }
        var state: UInt32 = 0, length = 0
        var output = [UniChar](repeating: 0, count: 4)
        let status = withExtendedLifetime(source) {
            UCKeyTranslate(UnsafeRawPointer(layout).assumingMemoryBound(to: UCKeyboardLayout.self), key,
                           UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, output.count, &length, &output)
        }
        return status == noErr && length == 1 && String(decoding: output.prefix(1), as: UTF16.self).lowercased() == character
    }

    /// A short-lived proof, never retained for a second action. No menu is opened or pressed here.
    struct MenuShortcut {
        let pid: pid_t
        let focus: AXUIElement
        let window: AXUIElement
        let item: AXUIElement
        let binding: MenuBinding

        @MainActor func current(key: UInt16) -> Bool {
            guard let now = Executor.focusedElement(), CFEqual(now, focus),
                  let active = AskBefore.standardWindow(pid: pid, focus: now, allowWindowFocus: CFEqual(focus, window)),
                  CFEqual(active, window),
                  let fresh = AskBefore.readBinding(item), fresh == binding,
                  AskBefore.layoutMatches(key, fresh.character.isEmpty ? "n" : fresh.character.lowercased())
            else { return false }
            if key == UInt16(kVK_Space), !AskBefore.nonEditingFocus(now) { return false }
            return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.04)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    static func related(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let result = attribute(element, name), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    static func standardWindow(pid: pid_t, focus: AXUIElement, allowWindowFocus: Bool = false) -> AXUIElement? {
        var owner: pid_t = 0
        guard AXUIElementGetPid(focus, &owner) == .success, owner == pid,
              let window = related(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              attribute(window, kAXSubroleAttribute) as? String == "AXStandardWindow",
              attribute(window, kAXModalAttribute) as? Bool != true else { return nil }
        if allowWindowFocus && CFEqual(window, focus) { return window }
        guard let target = related(focus, kAXWindowAttribute), CFEqual(window, target) else { return nil }
        return window
    }

    private static func readBinding(_ item: AXUIElement) -> MenuBinding? {
        let fields = [kAXRoleAttribute, kAXTitleAttribute, kAXMenuItemCmdCharAttribute,
                      kAXMenuItemCmdModifiersAttribute, kAXMenuItemCmdVirtualKeyAttribute, kAXEnabledAttribute] as CFArray
        AXUIElementSetMessagingTimeout(item, 0.04)
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(item, fields, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
              let values = raw as? [AnyObject], values.count == 6, values[0] as? String == "AXMenuItem" else { return nil }
        return MenuBinding(title: values[1] as? String ?? "", character: values[2] as? String ?? "",
                           modifiers: values[3] as? Int, virtualKey: values[4] as? Int,
                           enabled: (values[5] as? Bool) == true)
    }

    static func draftShortcut(pid: pid_t, key: UInt16) -> MenuShortcut? {
        guard key == UInt16(kVK_ANSI_N) else { return nil }
        return menuShortcut(pid: pid, key: key, character: "n", titles: draftNames)
    }

    private static func nonEditingFocus(_ element: AXUIElement) -> Bool {
        let facts = Executor.focusFacts(element)
        return facts.readable && !facts.takesText && !facts.secret && !facts.chain.contains(where: { $0.protected })
    }

    static func playbackShortcut(pid: pid_t, key: UInt16) -> MenuShortcut? {
        guard key == UInt16(kVK_Space), let focus = Executor.focusedElement(), nonEditingFocus(focus) else { return nil }
        return menuShortcut(pid: pid, key: key, character: " ", titles: ConsequenceGate.playbackTitles, modifiers: noCommand)
    }

    /// Inspect the front application's top-level menu commands only. Nested services,
    /// page content and an app's name cannot authorize a shortcut.
    static func menuShortcut(pid: pid_t, key: UInt16, character: String, titles: Set<String>,
                             modifiers: Int = 0, allowWindowFocus: Bool = false) -> MenuShortcut? {
        guard pid > 0, pid != getpid(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focus = Executor.focusedElement(),
              let window = standardWindow(pid: pid, focus: focus, allowWindowFocus: allowWindowFocus || key == UInt16(kVK_ANSI_N)),
              let bar = related(AXUIElementCreateApplication(pid), kAXMenuBarAttribute),
              let headings = attribute(bar, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        let deadline = ContinuousClock.now + .milliseconds(200)
        var bindings: [MenuBinding] = []
        var elements: [AXUIElement] = []
        for heading in headings {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            guard let menus = attribute(heading, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for menu in menus {
                guard let items = attribute(menu, kAXChildrenAttribute) as? [AXUIElement] else { continue }
                for item in items {
                    guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
                    guard let binding = readBinding(item) else { continue }
                    bindings.append(binding)
                    elements.append(item)
                }
            }
        }
        guard let index = menuBinding(in: bindings, key: key, character: character,
                                      layoutMatches: layoutMatches(key, character), titles: titles,
                                      modifiers: modifiers) else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(elements[index], &owner) == .success, owner == pid else { return nil }
        return MenuShortcut(pid: pid, focus: focus, window: window, item: elements[index], binding: bindings[index])
    }
}
