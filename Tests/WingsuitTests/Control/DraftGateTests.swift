import AppKit
import Carbon.HIToolbox
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func verifiedDraftCommandsAgreeAcrossClickAndShortcut() {
        typealias Gate = ConsequenceGate
        let n = UInt16(kVK_ANSI_N)
        func verified(_ title: String, char: String = "", key: Int? = Int(kVK_ANSI_N)) -> Bool {
            let item = AskBefore.MenuBinding(title: title, character: char, modifiers: 0, virtualKey: key, enabled: true)
            return AskBefore.draftBinding(in: [item], key: n, layoutMatches: true) != nil
        }
        for title in ["Compose", "Compose New Message…", "New Message..."] {
            #expect(verified(title))
            #expect(verified(title, char: "N"))
            #expect(!verified(title, char: "M"))
            #expect(!verified(title, key: nil))
            let button = Executor.Element(role: "AXButton", label: title, enabled: true)
            #expect(Gate.decide(Gate.click(button)) == .allow)
            #expect(Gate.decide(Gate.click(button, effect: "send")) == .ask)
            #expect(Gate.target(role: "AXButton", label: title, structure: .defaultButton) == .commit)
        }
        for title in ["Compose and Send", "Delete Draft", "New Message to Team", "Send", "New"] {
            #expect(!verified(title))
            #expect(Gate.shortcut("n", flags: .maskCommand, draft: verified(title)).target != .draft)
        }
    }

    @Test func typingInTextFragmentsRequiresDirectWritableEditor() {
        let text = TextEvidence(role: "AXStaticText")
        let editor = TextEvidence(role: "AXTextField", rangeSettable: true, selectedTextSettable: true)
        let field = Executor.FocusFacts.judged(chain: [text, editor])
        #expect(!field.takesSeveralLines)
        #expect(ConsequenceGate.decide(ConsequenceGate.typing(field)) == .allow)
        let unsafe: [[TextEvidence]] = [
            [text], [text, .init(role: "AXTextField")], [text, .init(role: "AXGroup"), editor],
            [.init(role: "AXButton"), editor], [text, editor, .init(role: "AXGroup", protectedContent: true)]
        ]
        for chain in unsafe {
            #expect(ConsequenceGate.decide(ConsequenceGate.typing(.judged(chain: chain))) != .allow)
        }
        #expect(ConsequenceGate.decide(ConsequenceGate.typing(.judged(chain: [text, editor], secret: true))) == .block)
    }
}
