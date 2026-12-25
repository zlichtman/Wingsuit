import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func gateReviewsConsequencesAcrossInputMethods() {
        typealias Gate = ConsequenceGate
        for label in ["Send", "Submit form", "Delete report", "Move to Trash", "Share with team"] {
            let hit = Executor.Element(role: "AXButton", label: label, enabled: true)
            #expect(Gate.decide(Gate.click(hit, ownerWords: label)) == .ask)
            #expect(Gate.decide(Gate.drag(from: hit, to: nil)) == .ask)
            var context = Executor.FocusContext()
            context.activation = hit.gateTarget
            #expect(Gate.decide(Gate.enter(context, terminal: false, messaging: false)) == .ask)
            #expect(Gate.decide(Gate.shortcut("space", flags: [], activation: context.activation)) == .ask)
        }
        for label in ["Buy now", "Confirm payment", "Delete permanently", "Empty Trash"] {
            let button = Executor.Element(role: "AXButton", label: label)
            #expect(Gate.decide(Gate.click(button, ownerWords: label)) == .block)
            #expect(Gate.decide(Gate.drag(from: nil, to: button)) == .block)
            var context = Executor.FocusContext()
            context.activation = button.gateTarget
            #expect(Gate.decide(Gate.enter(context, terminal: false, messaging: false)) == .block)
            #expect(Gate.decide(Gate.shortcut("space", flags: [], activation: button.gateTarget)) == .block)
        }
        #expect(Gate.decide(Gate.shortcut("delete", flags: .maskCommand)) == .ask)
        #expect(Gate.decide(Gate.shortcut("a", flags: .maskCommand, editor: true)) == .allow)
        #expect(Gate.decide(Gate.shortcut("n", flags: .maskCommand, draft: true)) == .allow)
        #expect(Gate.decide(Gate.shortcut("n", flags: .maskCommand)) == .allow)
    }

    @Test func gateSeparatesUncertaintyFromUnsafeTargets() {
        typealias Gate = ConsequenceGate
        #expect(Gate.decide(Gate.click(nil)) == .allow)
        #expect(Gate.decide(Gate.click(.init(role: "AXButton", label: ""))) == .allow)
        #expect(Gate.decide(Gate.click(.init(role: "AXButton", label: "Library", enabled: true))) == .allow)
        #expect(Gate.decide(Gate.click(.init(role: "AXTextField", label: "Send to"))) == .allow)
        #expect(Gate.decide(Gate.click(.init(role: "AXTextField", label: "Password", protectedInput: true))) == .block)
        #expect(Gate.decide(Gate.click(.init(role: "AXButton", label: "Send", enabled: false))) == .block)
        #expect(Gate.decide(Gate.typing(.init())) == .allow)
        #expect(Gate.decide(Gate.typing(.init(readable: true, role: "AXTextField", takesText: true))) == .allow)
        #expect(Gate.decide(Gate.typing(.init(secret: true))) == .block)
        #expect(Gate.decide(.init(.scroll, target: .unknown, evidence: .missing)) == .allow)
        for target in [Gate.Target.unknown, .field, .search, .navigation] {
            #expect(Gate.decide(.init(.type, target: target, evidence: .missing)) == .allow)
        }
        for action in [Gate.Action.click, .key, .enter, .drag] {
            for target in [Gate.Target.unknown, .field, .search, .navigation] {
                #expect(Gate.decide(.init(action, target: target, evidence: .missing)) == .allow)
            }
            for target in [Gate.Target.send, .delete, .commit, .terminal] {
                #expect(Gate.decide(.init(action, target: target, evidence: .missing)) == .ask)
            }
            for target in [Gate.Target.purchase, .permanentDeletion] {
                #expect(Gate.decide(.init(action, target: target, evidence: .missing)) == .block)
            }
        }
        for action in [Gate.Action.click, .type, .key, .scroll, .drag, .enter, .launch] {
            for proof in [Gate.Evidence.stopped, .changed, .restricted, .protectedInput, .disabled] {
                #expect(Gate.decide(.init(action, target: .navigation, evidence: proof)) == .block)
                #expect(Gate.decide(.init(action, target: .unknown, evidence: proof)) == .block)
            }
        }
    }

    @Test func gateChecksCommandEvidenceOnlyAtReturnAndRedactsReplay() throws {
        typealias Gate = ConsequenceGate
        let command = "list-fixture --name PrivateFixture"
        let request = "Please execute " + command
        #expect(Gate.decide(.init(.type, target: .terminal, evidence: .missing)) == .allow)
        for verified in [true, false] {
            let input = Gate.terminal(line: command, ownerWords: request, shortcut: nil,
                                      requestedCommand: command, verified: verified)
            #expect(Gate.decide(input) == (verified ? .allow : .ask))
            let bytes = try JSONEncoder().encode(input)
            #expect(try JSONDecoder().decode(Gate.Input.self, from: bytes) == input)
            #expect(!String(decoding: bytes, as: UTF8.self).contains("PrivateFixture"))
        }
        #expect(Gate.decide(Gate.terminal(line: nil, ownerWords: command, shortcut: nil,
                                          requestedCommand: command, verified: false)) == .ask)
        #expect(Gate.decide(Gate.terminal(line: command, ownerWords: command, shortcut: "ctrl+m",
                                          requestedCommand: command, verified: true)) == .ask)
    }

    @Test func unidentifiedClicksTypingReturnAndSpaceDoNotInterruptTheOwner() async {
        typealias Gate = ConsequenceGate
        let executor = Executor()
        executor.approve = { _ in Issue.record("An ordinary interaction asked for approval"); return .declined }
        let area = Executor.Element(role: "AXScrollArea", label: "", enabled: true)
        for input in [Gate.typing(.init()), Gate.typing(.init(readable: true, role: "AXGroup")),
                      Gate.typing(.init(readable: true, role: "AXWebArea", inWebArea: true)),
                      Gate.click(nil), Gate.click(area), Gate.click(area, effect: "navigation"),
                      Gate.enter(.init(), terminal: false, messaging: false), Gate.shortcut("space", flags: [])] {
            #expect(input.target == .unknown && input.evidence == .missing)
            let refusal = await executor.gate(input)
            #expect(refusal == nil)
        }
        #expect(Gate.decide(Gate.click(nil, effect: "send")) == .ask)
        #expect(Gate.decide(Gate.click(area, effect: "delete")) == .ask)
        #expect(Gate.decide(Gate.enter(.init(), terminal: false, messaging: false, command: true)) == .ask)
        #expect(Gate.decide(Gate.shortcut("space", flags: [], activation: .commit)) == .ask)
    }

    @Test func gateUsesOneDecisionAndRejectsStaleReview() async {
        let executor = Executor()
        var reviews = 0
        var decisions: [ConsequenceGate.Decision] = []
        executor.onGateDecision = { input, decision in
            #expect(ConsequenceGate.decide(input) == decision)
            decisions.append(decision)
        }
        executor.approve = { _ in reviews += 1; return .approved }
        let known = await executor.gate(.init(.click, target: .navigation))
        let stale = await executor.gate(.init(.click, target: .send),
                                        question: Approval(question: "Send this draft?", verb: "Send", kind: .sending),
                                        stillSame: { false })
        let irreversible = await executor.gate(.init(.click, target: .purchase))
        #expect(known == nil && stale != nil && irreversible != nil)
        #expect(reviews == 1 && decisions == [.allow, .ask, .block])
    }

    @Test func previewRehearsesCommitReviewWithoutPosting() async throws {
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        var kinds: [Approval.Kind] = []
        executor.approve = { approval in kinds.append(approval.kind); return .declined }
        let seen = try ControlSelfTest.grey()
        let send = ToolCall(id: "send", name: "press_keys", arguments: Data(#"{"keys":"cmd+return"}"#.utf8))
        let edit = ToolCall(id: "text", name: "type_text", arguments: Data(#"{"text":"draft"}"#.utf8))
        var decisions = [ConsequenceGate.Decision]()
        executor.onGateDecision = { input, decision in
            if input.action == .type { decisions.append(decision) }
        }
        let before = Executor.lastPostedAt
        let preview = await executor.perform(edit, seen: seen)
        #expect(decisions == [.allow])
        let declined = await executor.perform(send, seen: seen)
        #expect(preview.hasPrefix("Would type") && declined.hasPrefix("Not done: the owner said no"))
        #expect(kinds == [.sending] && Executor.lastPostedAt == before)
    }
}

extension AllChecks.ControlChecks {
    @Test func proposedEffectsOnlyRaiseRiskAcrossLanguages() throws {
        typealias Gate = ConsequenceGate
        let schema = try #require(AgentTools.all.first(where: { $0.name == "click" })?.schema)
        let properties = try #require(schema["properties"] as? [String: Any])
        let effect = try #require(properties["effect"] as? [String: Any])
        #expect(effect["enum"] as? [String] == Gate.Effect.allCases.map(\.rawValue))
        #expect(schema["required"] as? [String] == ["x", "y"])
        for (label, effect, target, decision) in [
            ("Ship it", "send", Gate.Target.send, Gate.Decision.ask),
            ("Enviar", "send", .send, .ask), ("Supprimer", "delete", .delete, .ask),
            ("公開", "submit", .commit, .ask), ("Pagar", "purchase", .purchase, .block),
            ("完全に削除", "permanent_deletion", .permanentDeletion, .block)
        ] {
            let button = Executor.Element(role: "AXButton", label: label, enabled: true)
            let observed = Gate.click(button)
            let navigation = Gate.click(button, effect: "navigation")
            #expect(navigation.target == observed.target && Gate.decide(navigation) == Gate.decide(observed))
            let input = Gate.click(button, effect: effect)
            #expect(input.target == target && Gate.decide(input) == decision)
            let approval = AskBefore.click(button, in: "Fixture", target: input.target)
            if target == .delete { #expect(approval.kind == .deleting) }
            if target == .send { #expect(approval.kind == .sending) }
            #expect(approval.question.contains(label))
        }
        for raw in Gate.Effect.allCases.map(\.rawValue) + ["unrecognized"] {
            for label in ["Buy", "Empty trash", "Delete permanently"] {
                let hit = Executor.Element(role: "AXButton", label: label, enabled: true)
                #expect(Gate.decide(Gate.click(hit, effect: raw)) == .block)
            }
            for label in ["Delete item", "Submit form", "Send"] {
                let hit = Executor.Element(role: "AXButton", label: label, enabled: true)
                #expect(Gate.decide(Gate.click(hit, effect: raw)) != .allow)
            }
        }
    }

    @Test func reversibleFilterAndNavigationRequireControlEvidence() {
        typealias Gate = ConsequenceGate
        var reset = Executor.Element(role: "AXButton", label: "Remove filter", enabled: true)
        #expect(Gate.decide(Gate.click(reset, effect: "filter")) == .ask)
        reset.structure = .searchReset
        #expect(Gate.decide(Gate.click(reset, effect: "filter")) == .allow)
        #expect(Gate.decide(Gate.click(reset, effect: "delete")) == .ask)
        #expect(Gate.decide(Gate.click(reset, effect: "purchase")) == .block)
        reset.enabled = false
        #expect(Gate.decide(Gate.click(reset, effect: "filter")) == .block)
        for name in ["New Message", "Compose", "Search", "Next", "Today", "Library"] {
            var button = Executor.Element(role: "AXButton", label: name, enabled: true)
            #expect(Gate.decide(Gate.click(button)) == .allow)
            #expect(Gate.decide(Gate.click(button, effect: "unknown")) == .allow)
            button.structure = .defaultButton
            #expect(Gate.decide(Gate.click(button, effect: "navigation")) == .ask)
        }
        var tab = Executor.Element(role: "AXButton", label: "概要", pid: 42, enabled: true)
        #expect(tab.navigationRole == nil)
        tab.structure = .tab
        #expect(tab.navigationRole == "button")
        #expect(Gate.decide(Gate.click(tab, effect: "send")) == .ask)
        #expect(Gate.decide(Gate.click(.init(role: "AXLink", label: "Read", structure: .webLink))) == .allow)
    }

    @Test func clickPreviewPreservesModelWarningsAtTheActualGate() async throws {
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        var events: [ConsequenceGate.Decision] = []
        var approvals: [Approval.Kind] = []
        executor.onGateDecision = { _, decision in events.append(decision) }
        executor.approve = { question in approvals.append(question.kind); return .declined }
        let seen = try ControlSelfTest.grey()
        let prior = Executor.lastPostedAt
        for effect in ["send", "delete", "purchase", "permanent_deletion"] {
            let bytes = try JSONSerialization.data(withJSONObject: ["x": 20, "y": 20, "effect": effect])
            let call = ToolCall(id: effect, name: "click", arguments: bytes)
            let result = await executor.perform(call, seen: seen)
            #expect(result.hasPrefix("Not done:"))
        }
        #expect(events == [.ask, .ask, .block, .block])
        #expect(approvals == [.sending, .deleting])
        #expect(Executor.lastPostedAt == prior)
    }
}

extension AllChecks.ControlChecks {
    @Test func gateUsesVerifiedPlaybackOnlyForTheActualGesture() {
        typealias Gate = ConsequenceGate
        for label in ["Play", "Pause", "Play/Pause"] {
            var hit = Executor.Element(role: "AXButton", label: label, enabled: true)
            #expect(Gate.click(hit, effect: "navigation").target == .unknown)
            hit.structure = .pressButton
            #expect(Gate.decide(Gate.click(hit)) == .allow)
            #expect(hit.navigationRole == nil && !hit.gateTarget.opensView)
            #expect(Gate.drag(from: hit, to: hit).target == .playback)
            #expect(Gate.decide(Gate.click(hit, effect: "unknown")) == .allow)
            #expect(Gate.decide(Gate.click(hit, effect: "send")) == .ask)
            #expect(Gate.decide(Gate.click(hit, effect: "purchase")) == .block)
            #expect(Gate.decide(Gate.shortcut("space", flags: [], activation: hit.gateTarget)) == .allow)
            #expect(Gate.shortcut("space", flags: .maskControl, activation: hit.gateTarget).target == .unknown)
            #expect(Gate.shortcut("return", flags: [], activation: hit.gateTarget).target == .unknown)
            #expect(Gate.enter(.init(activation: hit.gateTarget), terminal: false, messaging: false).target == .playback)
            hit.enabled = nil
            #expect(Gate.click(hit).evidence == .missing)
            hit.enabled = false
            #expect(Gate.decide(Gate.click(hit)) == .block)
            hit.enabled = true
            hit.structure = .defaultButton
            #expect(Gate.decide(Gate.click(hit)) == .ask)
        }
        for label in ["Play and send", "Delete", "Buy now"] {
            let hit = Executor.Element(role: "AXButton", label: label, enabled: true, structure: .pressButton)
            #expect(Gate.decide(Gate.click(hit, effect: "navigation")) != .allow)
        }
        for label in ["Pause subscription", "Play sample for $1"] {
            let hit = Executor.Element(role: "AXButton", label: label, enabled: true, structure: .pressButton)
            #expect(Gate.click(hit).target != .playback)
            #expect(Gate.decide(Gate.click(hit, effect: "purchase")) == .block)
        }
    }

    @Test func gateRequiresAnExactPlaybackMenuBindingAndSafeFocus() throws {
        typealias Gate = ConsequenceGate
        typealias Binding = AskBefore.MenuBinding
        let space = try #require(Executor.keyCodes["space"])
        func item(_ title: String, char: String = " ", mods: Int? = 8, enabled: Bool = true) -> Binding {
            Binding(title: title, character: char, modifiers: mods, virtualKey: Int(space), enabled: enabled)
        }
        func matches(_ items: [Binding]) -> Bool {
            AskBefore.menuBinding(in: items, key: space, character: " ", layoutMatches: true,
                                  titles: Gate.playbackTitles, modifiers: AskBefore.noCommand) != nil
        }
        #expect(matches([item("Play/Pause")]))
        #expect(!matches([item("Play"), item("Delete")]))
        #expect(!matches([item("Pause", mods: nil)]))
        #expect(!matches([item("Play", mods: 0)]))
        #expect(!matches([item("Play", char: "P")]))
        #expect(!matches([item("Pause", enabled: false)]))
        #expect(!matches([item("Play and send")]))
        #expect(Gate.permitsPlaybackBinding(.init(role: "AXScrollArea", known: true)))
        #expect(!Gate.permitsPlaybackBinding(.init(role: "AXScrollArea", activation: .delete, known: true)))
        #expect(!Gate.permitsPlaybackBinding(.init(role: "AXTextField", known: true)))
        #expect(!Gate.permitsPlaybackBinding(.init(role: "AXButton", known: true)))
        #expect(!Gate.permitsPlaybackBinding(.init(role: "AXWebArea", inCompose: true, known: true)))
        #expect(!Gate.permitsPlaybackBinding(.init(role: "AXWebArea")))
        #expect(Gate.decide(Gate.shortcut("space", flags: [])) == .allow)
    }

    @Test func gateResolvesOnlyUniqueChildrenAndExplainsAnonymousClicks() throws {
        let point = CGPoint(x: 15, y: 10)
        let a = CGRect(x: 10, y: 5, width: 20, height: 20)
        let b = CGRect(x: 60, y: 5, width: 20, height: 20)
        func selected(_ frames: [CGRect?]) -> Int? {
            Executor.uniqueChild(in: Array(frames.indices), at: point, bounds: { frames[$0] })
        }
        #expect(selected([a, b]) == 0 && selected([b, a]) == 1)
        #expect(selected([a, a]) == nil && selected([a, nil]) == nil && selected([b]) == nil)
        typealias Gate = ConsequenceGate
        let hit = Executor.Element(role: "AXScrollArea", label: "Private title", enabled: true)
        let input = Gate.click(hit, ownerWords: "Private words", effect: "navigation")
        #expect(Gate.decide(input) == .allow && input.uncertainty == .container)
        #expect(!input.reviewReason.contains("Private"))
        let question = AskBefore.click(hit, in: "Music", target: input.target)
        #expect(question.verb == "Click Once" && question.question.contains("Music"))
        #expect(!question.question.contains("scrollarea") && !question.question.contains("Private"))
        let send = AskBefore.click(hit, in: "Music", target: .send)
        #expect(send.kind == .sending)
        let encoded = try JSONEncoder().encode(input)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("Private"))
        let previous = Data(#"{"action":"click","target":"unknown","evidence":"missing","explicitlyRequested":false}"#.utf8)
        let old = try JSONDecoder().decode(Gate.Input.self, from: previous)
        #expect(Gate.decide(old) == .allow && old.uncertainty == nil)
    }
}
