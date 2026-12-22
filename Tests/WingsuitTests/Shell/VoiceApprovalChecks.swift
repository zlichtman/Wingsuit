import AppKit
import WingsuitKernel
@testable import Wingsuit

/// Checks for answering Wingsuit's approval question by voice, and for the words heard while it is
/// up, with a scripted model and nothing posted to the Mac. The rules for which words answer, and
/// where words go, are checked in `SpokenTurn.check` and `OwnerWords.check`; these drive the task
/// itself, with the words added as `OwnerWords.route` says for that moment.
@MainActor
enum VoiceApprovalChecks {
    static func run() async {
        func check(_ title: String, _ ok: Bool) { WingsuitTests.check("approval by voice: \(title)", ok) }
        guard let screen = NSScreen.screens.first else { check("test display present", false); return }

        // Without echo cancellation, only a separate decision can settle this card.
        let asking = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        let card = UUID()
        func afterAction(_ words: String, _ source: OwnerWords.Source) -> Bool {
            OwnerWords.reviewedRoute(words, from: source, at: asking,
                                     heardDuring: card, visible: card) == .joinAfterAction
        }
        let heard = OwnerWords.Source.spoken(echoCancelled: false)
        let lyric = "Hold me, baby, tonight"
        let heldThenYes = await approvalTask(screen: screen, heardWhileAsked: lyric, afterAction: afterAction(lyric, heard), yes: true)
        check("unfiltered speech cannot undo a yes", heldThenYes.result == "Would press cmd+return.")
        check("those words reach the model once the action is over", heldThenYes.laterWords == [lyric])
        let other = "Use the other account"
        let heldThenNo = await approvalTask(screen: screen, heardWhileAsked: other, afterAction: afterAction(other, heard), yes: false)
        check("a no still declines, and the words still reach the model",
              heldThenNo.result.hasPrefix("Not done: the owner said no") && heldThenNo.laterWords == [other])
        // A correction reaches the next model turn and invalidates the old action even if
        // an affirmative response was already on the way.
        let revision = "Send it to Sam instead"
        for source in [OwnerWords.Source.typed(byOwnersHand: true), .spoken(echoCancelled: true)] {
            let joined = await approvalTask(screen: screen, heardWhileAsked: revision,
                                            afterAction: afterAction(revision, source), yes: true)
            check("an immediate correction stops the old action and joins once",
                  joined.result.hasPrefix("Not done") && joined.laterWords == [revision])
        }

        let question = Approval(question: "Press Command-Return in Mail? It usually sends.", verb: "Press \u{2318}Return")
        check("approval history omits labels, button titles and transcribed words",
              AppDelegate.approvalLine(question, yes: true, how: "by voice (private phrase)") == "other · approved by voice" &&
              AppDelegate.approvalLine(question, yes: false, how: "by typing") == "other · declined by typing" &&
              AppDelegate.approvalLine(question, yes: true, how: nil) == "other · approved by click")

        // The microphone's set-up, noted before anything is asked, goes with the next request.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Wingsuit-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let history = History(file: file)
        history.begin("Yesterday's request", model: "fixture")
        let line = "microphone: echo cancellation on (1 ch, 48000 Hz)"
        history.recordWithNextRequest(.note, line)
        let before = history.sections()
        history.begin("Today's request", model: "fixture")
        let after = history.sections()
        check("the microphone line never lands in an earlier chat",
              before.count == 1 && !before[0].lines.joined().contains(line) &&
              after.count == 2 && after[0].lines.joined().contains(line) && !after[1].lines.joined().contains(line) &&
              after[0].chatTitle == "Today's request")

        // Echo cancellation stays on unless another app is recording.
        check("only another app recording turns echo cancellation off",
              !Microphone.othersRecording([(pid: 100, recording: true), (pid: 200, recording: false)], me: 100) &&
              Microphone.othersRecording([(pid: 100, recording: false), (pid: 300, recording: true)], me: 100))
        print("microphone: another app is recording now: \(Microphone.inputInUseElsewhere() ? "yes" : "no")")
    }

    /// One scripted task whose only action, Command-Return, asks for approval. While asked, the
    /// owner's words `heardWhileAsked` are added (`afterAction`: held for the action's end, as
    /// `OwnerWords.route` decides for them), then the answer is `yes`. Returns what the action came to, and the owner's words the model
    /// got with the next results.
    private static func approvalTask(screen: NSScreen, heardWhileAsked words: String, afterAction: Bool,
                                     yes: Bool) async -> (result: String, laterWords: [String]) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Wingsuit-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let history = History(file: file)
        let canvas = Canvas { complete in complete(nil) }
        canvas.dryRun = true
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        let runner = TaskRunner(executor: executor, canvas: canvas, history: history)
        executor.approve = { [weak runner] _ in
            _ = runner?.add(ownerWords: words, afterAction: afterAction)
            return yes ? .approved : .declined
        }
        var looks = 0
        runner.observe = { _, _ in
            looks += 1
            return try ControlSelfTest.grey(looks.isMultiple(of: 2) ? 0.3 : 0.7)
        }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        var round = 0
        var result = ""
        var laterWords: [String] = []
        runner.nextStep = { _, _, turns, _, _ in
            round += 1
            if round == 1 {
                return stream([ToolCall(id: "send", name: "press_keys", arguments: Data(#"{"keys":"cmd+return"}"#.utf8))])
            }
            if round == 2, case let .results(results, _, _, ownerWords) = turns.last {
                result = results.first { $0.id == "send" }?.text ?? ""
                laterWords = ownerWords
            }
            let approved = result == "Would press cmd+return."
            let classification = approved
                ? #"{"operation":"answer","event":1,"item":1}"#
                : #"{"operation":"change","event":1,"item":1}"#
            let outcome = approved
                ? #"{"operation":"done","item":1,"evidence":"The reviewed shortcut was accepted in preview"}"#
                : #"{"operation":"blocked","item":1,"evidence":"Approval declined or superseded by the owner"}"#
            return stream([
                ToolCall(id: "event", name: "update_task", arguments: Data(classification.utf8)),
                ToolCall(id: "status", name: "update_task", arguments: Data(outcome.utf8)),
                ToolCall(id: "done", name: "done", arguments: Data(#"{"message":"Review resolved."}"#.utf8))
            ])
        }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        runner.run("Send the reply", choice: choice, key: nil, screen: screen)
        for await problem in ended.stream {
            WingsuitTests.check("the approval result and update were classified in one follow-up",
                                round == 2 && (problem == nil) == (result == "Would press cmd+return."))
        }
        return (result, laterWords)
    }

    private static func stream(_ calls: [ToolCall]) -> AsyncThrowingStream<StepEvent, Error> {
        AsyncThrowingStream { continuation in
            for call in calls {
                continuation.yield(.callOpened(name: call.name))
                continuation.yield(.callClosed(call))
            }
            continuation.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: nil)))
            continuation.finish()
        }
    }
}
