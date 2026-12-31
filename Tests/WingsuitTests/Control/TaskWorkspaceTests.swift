import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    // Inert handles for equality only. These tests make no AX queries, take
    // no screenshots, and never send keyboard or pointer events.
    private func handle(_ number: pid_t) -> TaskWorkspace.ID {
        .init(AXUIElementCreateApplication(900_000 + number))
    }

    private func scene(_ window: pid_t = 1, windows: [pid_t] = [1], tabs: [pid_t] = [10],
                       selected: pid_t = 10, launch: TimeInterval = 10) -> TaskWorkspace.View {
        .init(pid: 42, launched: Date(timeIntervalSince1970: launch),
              windows: windows.map { handle($0) }, window: handle(window),
              tabs: .init(members: tabs.map { handle($0) }, selected: handle(selected)),
              edited: false, browsing: true, composing: false,
              frame: CGRect(x: 10, y: 10, width: 300, height: 200))
    }

    @Test func workspaceDoesNotRequireTheModelToRememberCleanup() {
        func restore(_ workspace: String? = nil, result: String? = nil, note: Bool = false,
                     answer: String = "", lookup: Bool = false) -> Bool {
            TaskWorkspace.shouldRestore(workspace: workspace, result: result, note: note, answer: answer, lookup: lookup)
        }
        #expect(restore(result: "answer", answer: "The library closes at six."))
        #expect(restore(answer: "The library closes at six.", lookup: true))
        #expect(restore(note: true))
        #expect(restore(result: "visual", note: true))
        #expect(restore("finished"))
        #expect(!restore("keep", result: "answer", note: true, answer: "Here it is.", lookup: true))
        #expect(!restore("finished", result: "incomplete"))
        #expect(!restore("finished", result: "navigation", note: true))
        #expect(!restore("finished", result: "field_edit"))
        #expect(!restore(result: "navigation", note: true, lookup: true))
        #expect(!restore(result: "field_edit", answer: "A draft is ready."))
        #expect(!restore(result: "visual", answer: "Look at the highlighted control."))
        #expect(!restore(answer: "Opened the destination."))
        #expect(!restore(answer: "  ", lookup: true))
    }

    @Test func workspaceOnlyExemptsTheExactSearchOrNewlyFocusedAddressField() {
        var browser = scene()
        let address = handle(80)
        browser.toolbarField = address
        #expect(browser.queryField(intent: "enter_query", address: address) == address)
        #expect(browser.queryField(intent: "enter_query", address: nil) == nil)
        #expect(browser.queryField(intent: "enter_query", address: handle(81)) == nil)
        #expect(browser.queryField(intent: "edit_draft", address: address) == nil)
        browser.toolbarField = nil
        #expect(browser.queryField(intent: "enter_query", address: address) == nil)
        browser.searchField = handle(82)
        #expect(browser.queryField(intent: nil, address: nil) == handle(82))
        browser.composing = true
        #expect(browser.queryField(intent: "enter_query", address: nil) == nil)
    }

    @Test func workspaceAcceptsOnlyCompletedBookkeepingBeforeCleanup() {
        let update = ToolResult(id: "a", name: "update_task", text: "Part 2 is done.")
        #expect(StepReport.onlyBookkeeping([]))
        #expect(StepReport.onlyBookkeeping([update]))
        for (name, text) in [("update_task", "Not run: stale update"), ("update_task", ""),
                             ("clear", "Cleared."), ("press_keys", "Pressed cmd+t"), ("ask_owner", "Answered.")] {
            let result = ToolResult(id: "b", name: name, text: text)
            #expect(!StepReport.onlyBookkeeping([update, result]))
        }
    }

    @Test func workspaceTellsThePlannerWhatItCanPutAway() {
        let original = scene()
        var ledger = TaskWorkspace.Ledger(running: [], initial: nil)
        #expect(ledger.guidance(front: 42).contains("cmd+t"))
        ledger.record(.app, prior: nil, runningBefore: [], at: .distantPast, current: original)
        #expect(ledger.guidance(front: 42).contains("hide it only"))
        #expect(ledger.guidance(front: 43).contains("No verified"))
        let lookup = scene(tabs: [10, 11], selected: 11)
        ledger.record(.tab, prior: original, runningBefore: [], at: .now, current: lookup)
        #expect(ledger.guidance(front: 42).contains("new tab"))
        ledger.protect(lookup)
        #expect(ledger.guidance(front: 42) == TaskWorkspace.Receipt.edited.rawValue)
        ledger.ownerTookOver()
        #expect(ledger.guidance(front: 42).contains("No verified"))
    }

    @Test func workspaceOnlyRoutesAnExplicitSingleClose() {
        var args = ActionArguments()
        args.keys = "cmd+w"
        #expect(!TaskWorkspace.requestsClose("press_keys", args))
        args.intent = "restore_workspace"
        #expect(TaskWorkspace.requestsClose("press_keys", args))
        args.keys = "Shift + Command + W"
        #expect(TaskWorkspace.requestsClose("press_keys", args))
        #expect(!TaskWorkspace.requestsClose("click", args))
        args.effect = "delete"
        #expect(!TaskWorkspace.requestsClose("press_keys", args))
        args.effect = nil
        for chord in ["cmd+q", "cmd+h", "cmd+option+w", "shift+w", "w", "cmd+n"] {
            args.keys = chord
            #expect(!TaskWorkspace.requestsClose("press_keys", args))
        }
        typealias Gate = ConsequenceGate
        #expect(Gate.decide(Gate.shortcut("w", flags: [.maskCommand, .maskShift])) == .block)
        #expect(Gate.decide(Gate.shortcut("w", flags: [.maskCommand, .maskAlternate])) == .block)
        #expect(Gate.decide(Gate.shortcut("w", flags: .maskCommand)) == .allow)
        #expect(Gate.decide(Gate.shortcut("n", flags: [.maskCommand, .maskShift])) == .allow)
    }

    @Test func workspaceRequiresSingleTabProofForACloseTabMenuInANewWindow() throws {
        #expect(TaskWorkspace.chord("Shift + Command + N") == "cmd+shift+n")
        let original = scene()
        var log = TaskWorkspace.Ledger(running: [42], initial: original)
        let fresh = scene(2, windows: [2, 1], tabs: [20], selected: 20)
        let mixed = scene(2, windows: [2, 1], tabs: [20, 21], selected: 20)
        let detached = scene(2, windows: [2, 1], tabs: [10], selected: 10)
        log.record(.window, prior: original, runningBefore: [], at: .now, current: detached)
        #expect(log.items.isEmpty)
        log = TaskWorkspace.Ledger(running: [42], initial: original)
        log.record(.window, prior: original, runningBefore: [], at: .now, current: mixed)
        #expect(log.items.isEmpty)
        log = TaskWorkspace.Ledger(running: [42], initial: original)
        log.record(.window, prior: original, runningBefore: [], at: .now, current: fresh)
        let item = try #require(log.items.last)
        #expect(item.menuTitles(app: "Fixture") == ["close window", "close tab"])
        #expect(!item.canRestore(mixed))
        var noStrip = fresh
        noStrip.tabs = .init(members: [], selected: nil)
        let hidden = TaskWorkspace.Item(kind: .window, prior: original, opened: noStrip)
        #expect(hidden.menuTitles(app: "Fixture") == ["close window"])
        log.retireLast()
        #expect(log.items.isEmpty)
    }

    @Test func workspaceOwnerInputProtectsOlderTabsButNewWorkCanStillClose() {
        let original = scene()
        let adopted = scene(tabs: [10, 11], selected: 11)
        let next = scene(tabs: [10, 11, 12], selected: 12)
        var log = TaskWorkspace.Ledger(running: [42], initial: original)
        log.record(.tab, prior: original, runningBefore: [], at: .now, current: adopted)
        log.searched(adopted)
        #expect(log.items.last?.lookup == true)
        log.ownerTookOver()
        #expect(log.items.isEmpty)
        log.record(.tab, prior: original, runningBefore: [], at: .now, current: adopted)
        #expect(log.items.isEmpty)
        log.record(.tab, prior: adopted, runningBefore: [], at: .now, current: next)
        log.searched(adopted)
        #expect(log.items.count == 1 && log.items.last?.lookup == false)
        #expect(log.items.last?.canRestore(next) == true)
        #expect(log.items.last?.canRestore(adopted) == false)
        log.searched(next)
        #expect(log.items.last?.lookup == true)
        log.protect(next)
        #expect(log.items.last?.canRestore(next) == false)
    }

    @Test func workspaceOnlyHidesAProvenNewProcess() throws {
        let at = Date(timeIntervalSince1970: 20)
        let current = scene(launch: 21)
        for (initial, prior, snapshot) in [
            ([42], [], current), ([], [42], current), ([], [], scene()),
            ([], [], scene(windows: [1, 2], launch: 21))
        ] {
            var log = TaskWorkspace.Ledger(running: Set(initial.map(pid_t.init)), initial: nil)
            log.record(.app, prior: nil, runningBefore: Set(prior.map(pid_t.init)), at: at, current: snapshot)
            #expect(log.items.isEmpty)
        }
        var log = TaskWorkspace.Ledger(running: [], initial: nil)
        log.record(.app, prior: nil, runningBefore: [], at: at, current: current)
        let app = try #require(log.items.first)
        #expect(app.kind.character == "h")
        #expect(app.canRestore(current))
        #expect(!app.canRestore(scene(launch: 22)))
        #expect(!app.canRestore(scene(2, windows: [2], launch: 21)))
        var draft = current
        draft.composing = true
        #expect(!app.canRestore(draft))
        log.protect(current)
        #expect(log.items.first?.canRestore(current) == false)
    }

    @Test func workspaceRequiresOneNewSelectedTabAndRestoresInReverseOrder() throws {
        let initial = scene()
        let second = scene(tabs: [10, 11], selected: 11)
        let third = scene(tabs: [10, 11, 12], selected: 12)
        var log = TaskWorkspace.Ledger(running: [42], initial: initial)
        log.record(.tab, prior: initial, runningBefore: [], at: .now, current: second)
        log.record(.tab, prior: second, runningBefore: [], at: .now, current: third)
        #expect(log.items.count == 2)
        var front = third
        for item in log.items.reversed() {
            #expect(item.canRestore(front))
            #expect(item.kind.character == "w")
            #expect(!item.canRestore(initial))
            front = try #require(item.prior)
        }
        #expect(front.sameTarget(as: initial))
        log.protect(third)
        #expect(log.items.last?.canRestore(third) == false)
        #expect(log.items.first?.canRestore(second) == true)
    }

    @Test func workspaceNeverInfersNewOwnershipFromFocusOrReplacedIdentities() {
        let initial = scene(tabs: [10, 11], selected: 11)
        var log = TaskWorkspace.Ledger(running: [42], initial: initial)
        let before = scene()
        var unreadable = before
        unreadable.tabs = nil
        for view in [before, initial, unreadable, scene(tabs: [10, 12], selected: 10),
                     scene(tabs: [10, 11, 12], selected: 12), scene(tabs: [11, 12], selected: 12),
                     scene(tabs: [10, 12], selected: 12, launch: 99),
                     scene(2, windows: [2], tabs: [10, 12], selected: 12)] {
            log.record(.tab, prior: before, runningBefore: [], at: .now, current: view)
        }
        log.record(.tab, prior: unreadable, runningBefore: [], at: .now, current: scene(tabs: [10, 12], selected: 12))
        #expect(log.items.isEmpty)
    }

    @Test func workspaceLeavesExistingWindowsDraftsEditsAndUncertainDocumentsAlone() throws {
        let before = scene()
        let new = scene(2, windows: [2, 1], tabs: [20], selected: 20)
        var existing = TaskWorkspace.Ledger(running: [42], initial: scene(windows: [1, 2]))
        existing.record(.window, prior: before, runningBefore: [], at: .now, current: new)
        #expect(existing.items.isEmpty)
        var log = TaskWorkspace.Ledger(running: [42], initial: before)
        var draft = new
        draft.composing = true
        log.record(.window, prior: before, runningBefore: [], at: .now, current: draft)
        #expect(log.items.isEmpty)
        log = TaskWorkspace.Ledger(running: [42], initial: before)
        log.record(.window, prior: before, runningBefore: [], at: .now, current: new)
        let item = try #require(log.items.first)
        #expect(item.canRestore(new))
        var unreadable = new
        unreadable.edited = nil
        var modified = new
        modified.edited = true
        var document = new
        document.browsing = false
        for view in [before, unreadable, modified, document, draft, scene(2, windows: [2, 1, 3])] {
            #expect(!item.canRestore(view))
        }
        log.protect(nil)
        #expect(log.items.first?.canRestore(new) == false)
    }

    @Test func workspaceBindsOnlyTheIntendedMenuCommand() throws {
        let key = try #require(Executor.keyCodes["w"])
        func command(_ title: String, modifiers: Int? = 0, enabled: Bool = true) -> AskBefore.MenuBinding {
            .init(title: title, character: "w", modifiers: modifiers, virtualKey: Int(key), enabled: enabled)
        }
        func matches(_ bindings: [AskBefore.MenuBinding], layout: Bool = true) -> Bool {
            AskBefore.menuBinding(in: bindings, key: key, character: "w", layoutMatches: layout,
                                  titles: [TaskWorkspace.Kind.tab.title(app: "Fixture")]) != nil
        }
        let close = command("Close Tab")
        #expect(matches([close]))
        #expect(!matches([close], layout: false))
        #expect(!matches([close, command("Close Window")]))
        #expect(!matches([command("Close Window")]))
        #expect(!matches([command("Close Tab", modifiers: nil)]))
        #expect(!matches([command("Close Tab", enabled: false)]))
        #expect(!Executor.needsShortcutApproval("h", flags: .maskCommand))
    }
}
