import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func terminalsAreWorkedLikeAnyApp() {
        #expect(!Executor.isOwnersAlone("com.mitchellh.ghostty") && Executor.mayLaunch("com.apple.Terminal"))
        #expect(!Executor.mayLaunch("com.apple.systempreferences"))
        #expect(Executor.said("brew list", in: "Open Ghosty and run BrewList and everything"))
        #expect(!Executor.said("rm -rf build", in: "clean up the project"))
        #expect(!Executor.said("ls", in: "what else is here"))
    }

    @Test func accessAndDeletionReview() {
        for mode in ControlSetting.allCases {
            let access = ControlGate.access(for: mode, screenAllowed: true, controlAllowed: false)
            #expect((access.engine == .taskLoop) == (mode == .practice))
        }
        for label in ["Delete", "Delete Budget.xlsx", "Move Budget.xlsx to Trash"] {
            let button = Executor.Element(role: "AXButton", label: label)
            #expect(button.isConsequential)
            let question = AskBefore.click(button, in: "Fixture")
            #expect(question.kind == .deleting)
            #expect(question.question.contains(label))
        }
        #expect(Executor.Element(role: "AXButton", label: "Permanently delete Budget.xlsx").isOwnersToClick)
        #expect(Executor.Element(role: "AXMenuItem", label: "Move to Trash").isConsequential)
    }

    @Test func draftRoutingUsesUniqueVisibleButtonEvidence() {
        let control = Executor.Mark(role: "button", label: "New Message", center: CGPoint(x: 45, y: 18))
        #expect(AskBefore.draftButton(in: [control]) == control)
        #expect(AskBefore.draftButton(in: [control, control]) == nil)
        for label in ["Send", "Send New Message", "Delete Draft", "New", "Reply"] {
            let button = Executor.Mark(role: "button", label: label, center: control.center)
            #expect(AskBefore.draftButton(in: [button]) == nil)
        }
        #expect(AskBefore.draftButton(in: [.init(role: "text field", label: control.label, center: control.center)]) == nil)
        #expect(!Executor.needsShortcutApproval("n", flags: .maskCommand))
        #expect(!Executor.needsShortcutApproval("a", flags: .maskCommand))
    }

    @Test func onlyVerifiedNewMessageBindingsAreClassifiedAsDrafts() throws {
        let n = try #require(Executor.keyCodes["n"])
        typealias Binding = AskBefore.MenuBinding
        func command(_ title: String = "New Message", char: String = "N", mods: Int? = 0,
                     code: Int? = nil, enabled: Bool = true) -> Binding {
            Binding(title: title, character: char, modifiers: mods, virtualKey: code, enabled: enabled)
        }
        func allowed(_ items: [Binding]) -> Bool {
            AskBefore.draftBinding(in: items, key: n, layoutMatches: true) != nil
        }
        #expect(allowed([command()]))
        #expect(allowed([command("New Window", mods: 1), command(char: "n", code: Int(n))]))
        for title in ["Send", "Delete", "Send New Message", "New", "New Window", "New Message and Send", ""] {
            #expect(!allowed([command(title)]))
        }
        #expect(!allowed([command(enabled: false)]))
        #expect(!allowed([command(char: "M")]))
        #expect(!allowed([command(code: 1)]))
        #expect(!allowed([command(), command("Send")]))
        #expect(!allowed([command(), command()]))
        #expect(!allowed([command(mods: nil)]))
        for mods in [1, 2, 4, 8] { #expect(!allowed([command(mods: mods)])) }
        #expect(AskBefore.draftBinding(in: [command()], key: n, layoutMatches: false) == nil)
        #expect(!Executor.needsShortcutApproval("n", flags: .maskCommand, appID: "com.apple.mail"))
        #expect(Executor.needsShortcutApproval("delete", flags: .maskCommand))
    }

    @Test func editableTextEvidenceIsRequiredForSelectAll() {
        let text = TextEvidence(role: "AXTextField", rangeSettable: true, valueSettable: true)
        #expect(text.canSelectAll)
        #expect(!TextEvidence(role: "AXTextField").canSelectAll)
        #expect(!TextEvidence(role: "AXRow", rangeSettable: true, valueSettable: true).canSelectAll)
        for key in [\TextEvidence.explicitlyReadOnly, \TextEvidence.protectedContent] {
            var blocked = text
            blocked[keyPath: key] = true
            #expect(!blocked.canSelectAll)
            #expect(ConsequenceGate.decide(ConsequenceGate.typing(.judged(chain: [blocked]))) == .block)
            #expect(ConsequenceGate.decide(ConsequenceGate.typing(.judged(chain: [text, blocked]))) == .block)
        }
        var disabled = text
        disabled.enabled = false
        #expect(!disabled.canSelectAll)
        #expect(ConsequenceGate.decide(ConsequenceGate.typing(.judged(chain: [disabled]))) == .block)
    }

    @Test func incompleteScreensAndSettingsTargetsStopActions() throws {
        let image = try ControlSelfTest.grey().image
        #expect(Executor.difference(image, image) == 0)
        #expect(Executor.difference(nil, image) == 255)
        #expect(Executor.difference(image, nil) == 255)
        let frame = CGRect(x: 2, y: 10, width: 800, height: 650)
        let page = Executor.SettingsSpot(number: 4, frame: frame, ownersPage: true, inContent: true)
        #expect(!page.permits(scroll: false))
        #expect(page.permits(scroll: true))
        let sidebar = Executor.SettingsSpot(number: 4, frame: frame, ownersPage: true, inContent: false)
        #expect(sidebar.permits(scroll: false))
        #expect(page != sidebar)
        #expect(page != Executor.SettingsSpot(number: 5, frame: frame, ownersPage: true, inContent: true))
    }

    @Test func fallbackChecksBothSidesAndNeedsABaseline() {
        #expect(!Executor.readBack("XX", before: nil, after: "XX"))
        #expect(!Executor.readBack("XX", before: "left right", after: "left XX"))
        #expect(!Executor.readBack("XX", before: "left right", after: "left XXXXright"))
        #expect(Executor.readBack("XX", before: "left right", after: "left XXright"))
        let selection = NSRange(location: 1, length: 3)
        #expect(Executor.readBack("X", before: "abcde", after: "aXe", selection: selection))
        #expect(!Executor.readBack("X", before: "abcde", after: "aXextra", selection: selection))
    }

    @Test func routineNavigationAndQuitting() {
        for key in ["w", "t", "l", "r", "f", "[", "]"] {
            #expect(!Executor.needsShortcutApproval(key, flags: .maskCommand, appID: "com.apple.Safari"))
        }
        #expect(!Executor.needsShortcutApproval("w", flags: .maskCommand, appID: "com.apple.TextEdit"))
        #expect(!Executor.needsShortcutApproval("w", flags: [.maskCommand, .maskShift], appID: "com.apple.Safari"))
        #expect(!Executor.needsShortcutApproval("t", flags: .maskCommand))
        #expect(!Executor.needsShortcutApproval("tab", flags: [.maskControl, .maskShift]))
        #expect(Executor.needsShortcutApproval("q", flags: .maskCommand))
        #expect(Executor.needsShortcutApproval("delete", flags: .maskCommand))
        #expect(!Executor.needsShortcutApproval("q", flags: .maskCommand, appID: "com.apple.TextEdit"))
        #expect(Executor.needsShortcutApproval("q", flags: .maskCommand, appID: "com.apple.finder"))
    }

    @Test func staleScreenCannotAuthorizeKeyboardInput() throws {
        var screen = try ControlSelfTest.grey()
        #expect(!screen.stillTargets(nil))
        screen.observedAppPID = 21
        #expect(screen.stillTargets(21))
        #expect(!screen.stillTargets(22))
        #expect(screen.capturedFrontPID == nil)
        screen.capturedFrontPID = 22
        #expect(!screen.stillTargets(21))
        #expect(screen.stillTargets(22))
    }

    @Test func onlyClarificationsHaveAnAnswerField() {
        let model = CapsuleModel()
        model.compact = true
        model.visible = true
        model.awaitingInformation = true
        model.notice = "Which project?"
        model.noticeSecondButton = "Skip"
        #expect(model.displayedReview == nil)
        #expect(model.panelWidth >= CapsuleView.width)
        var received: [String] = []
        model.onSubmit = { received.append($0) }
        model.text = "  Project A  "
        model.sendText()
        model.sendText()
        #expect(received == ["Project A"] && model.text.isEmpty)
        #expect(model.displayedReview == nil)
    }

    @Test func appSpellingNeedsASingleTarget() {
        let names = [["ghostty"], ["terminal"]]
        #expect(Executor.matchApplication("Ghosty", names: names) == 0)
        #expect(Executor.matchApplication("Ghosty", names: names, exactOnly: true) == nil)
        #expect(Executor.matchApplication("Ghosty", names: names + [["ghostly"]]) == nil)
        #expect(Executor.matchApplication("term", names: names) == nil)
    }
}
