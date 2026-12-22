import AppKit
import ApplicationServices
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func onlyStructuralSearchFieldsBindTheNextEdit() {
        typealias Target = Executor.SearchTarget
        #expect(Target.isSearch(role: "AXSearchField", subrole: nil))
        #expect(Target.isSearch(role: "AXTextField", subrole: "AXSearchField"))
        #expect(Target.isSearch(role: "AXComboBox", subrole: "AXSearchField"))
        #expect(!Target.isSearch(role: "AXTextField", subrole: nil))
        #expect(!Target.isSearch(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(!Target.isSearch(role: "AXButton", subrole: "AXSearchField"))
        #expect(!Target.isSearch(role: "AXStaticText", subrole: "AXSearchField"))
    }

    @Test func sameNameDoesNotTransferFocusToALibraryFilter() {
        // Synthetic opaque references for equality only. No UI queries or input.
        typealias Target = Executor.SearchTarget
        let first = Executor.ControlIdentity(AXUIElementCreateApplication(getpid()))
        let other = Executor.ControlIdentity(AXUIElementCreateSystemWide())
        let target = Target(field: first, pid: 8, window: other)
        #expect(target.accepts(target, enabled: true, kind: .singleLine))
        #expect(!target.accepts(nil, enabled: true, kind: .singleLine))
        #expect(!target.accepts(target, enabled: nil, kind: .singleLine))
        #expect(!target.accepts(target, enabled: false, kind: .singleLine))
        #expect(!target.accepts(target, enabled: true, kind: .multiline))
        #expect(!target.accepts(target, enabled: true, kind: .richText))
        for changed in [Target(field: other, pid: 8, window: other), Target(field: first, pid: 8, window: first),
                        Target(field: first, pid: 9, window: other), Target(field: first, pid: 8, window: nil)] {
            #expect(!target.accepts(changed, enabled: true, kind: .singleLine))
        }
        let unreadable = Target(field: first, pid: 8, window: nil)
        #expect(!unreadable.accepts(unreadable, enabled: true, kind: .singleLine))
    }

    @Test func searchBindingSurvivesSelectionAndEndsOnNavigation() {
        typealias Target = Executor.SearchTarget
        #expect(Target.keepsField(key: "a", flags: .maskCommand))
        #expect(Target.keepsField(key: "delete", flags: []))
        #expect(Target.keepsField(key: "left", flags: .maskShift))
        #expect(!Target.keepsField(key: "tab", flags: []))
        #expect(!Target.keepsField(key: "escape", flags: []))
        #expect(!Target.keepsField(key: "n", flags: .maskCommand))
        #expect(!Target.keepsField(key: "l", flags: .maskCommand))
    }
}
