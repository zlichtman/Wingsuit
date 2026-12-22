import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.VoiceChecks {
    @Test func approvalRequiresAWholeAnswer() {
        let review = UUID()
        let moment = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        for source in [OwnerWords.Source.typed(byOwnersHand: true), .spoken(echoCancelled: true), .micOff(echoCancelled: true)] {
            func route(_ text: String) -> OwnerWords.Route {
                OwnerWords.reviewedRoute(text, from: source, at: moment, heardDuring: review, visible: review)
            }
            for text in ["Yes, go ahead.", "Okay, yes please!", "Sure, do it.", "Wingsuit, yes.", "Uh huh.", "Mm-hmm."] {
                #expect(route(text) == .approve, "\(source) • \(text)")
            }
            for text in ["not sure", "not approved", "never send it", "never run it", "yes, do not send it",
                         "No, yes", "Yes? Go ahead", "Yes…", "Yes,", "Not right", "Hardly sure", "yes / no",
                         "yeah right", "Yes 👎", "Yes, but only after I check the address"] {
                #expect(route(text) != .approve, "\(source) • \(text)")
            }
            #expect(route("No, don’t do it.") == .decline)
            #expect(route("Use the other draft instead.") == .joinDeclining)
        }
    }

    @Test func pendingSpeechBlocksOnlyAffirmativesAndNeverQueuesThem() async {
        let voice = Voice()
        let card = CapsuleModel()
        card.visible = true
        let asking = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        var blocked = 0
        var answers: [Bool] = []
        let answer = AppDelegate.approvalResponder(voice: voice, blocked: { blocked += 1 }) { yes, _ in
            answers.append(yes)
        }
        card.presentApproval(Approval(question: "Send?", verb: "Send")) { answer($0, nil) }
        let review = card.displayedReview
        #expect(review != nil)
        let pending = voice.finishPending({ ("No.", []) }) { text, _ in
            let route = OwnerWords.reviewedRoute(text, from: .micOff(echoCancelled: true), at: asking,
                                                 heardDuring: review, visible: card.displayedReview)
            #expect(route == .decline)
            answer(route == .approve, "by voice")
        }
        card.onNoticeButton?()
        answer(true, "by typing")
        answer(true, "by voice")
        #expect(blocked == 3)
        #expect(answers.isEmpty)
        await pending.value
        answer(true, nil)
        #expect(answers == [false])
    }

    @Test func loneYesSettlesOnceAndStopCanAlwaysWithdraw() async {
        let voice = Voice()
        let card = UUID()
        let asking = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        for stop in [false, true] {
            var answers: [Bool] = []
            let answer = AppDelegate.approvalResponder(voice: voice, blocked: { Issue.record("Unexpected block") }) {
                yes, _ in answers.append(yes)
            }
            let pending = voice.finishPending({ ("Yes.", []) }) { text, _ in
                let route = OwnerWords.reviewedRoute(text, from: .micOff(echoCancelled: true), at: asking,
                                                     heardDuring: card, visible: card)
                #expect(route == .approve)
                answer(route == .approve, "by voice")
            }
            if stop { answer(false, "withdrawn") }
            await pending.value
            #expect(answers == [!stop])
        }
    }

    @Test func stopInvalidatesOutstandingFinalsEvenWithTheMicOff() async {
        var session = ListeningSession()
        let opening = session.generation
        session.end()
        #expect(session.generation != opening)

        let voice = Voice()
        var delivered: [String] = []
        let stale = voice.finishPending({ ("Open the file.", []) }) { text, _ in delivered.append(text) }
        #expect(voice.midUtterance)
        voice.cancel()
        #expect(!voice.midUtterance)
        let fresh = voice.finishPending({ ("New task.", []) }) { text, _ in delivered.append(text) }
        #expect(voice.midUtterance)
        await stale.value
        await fresh.value
        #expect(delivered == ["New task."])
        #expect(!voice.midUtterance)
    }

    @Test func interruptingRepliesRequiresAVisibleEchoCancelledMic() {
        for listening in [false, true] {
            for echo in [false, true] {
                for visible in [false, true] {
                    let allowed = ListeningSession.canInterrupt(listening: listening, echoCancelled: echo, visible: visible)
                    #expect(allowed == (listening && echo && visible))
                }
            }
        }
    }

    @Test func interruptOnceBeforeTheFinalAndRejectPlayback() {
        var overlap = ReplyOverlap(reply: "Your document is ready. Open the folder.")
        var stops = 0
        func sample(_ talking: Bool, _ seconds: Double) {
            if overlap.heard(speech: talking, seconds: seconds) { stops += 1 }
        }
        // A tap and isolated background noise don't stop playback.
        sample(true, 0.03)
        sample(false, 0.4)
        sample(true, 0.04)
        #expect(stops == 0)
        sample(true, 0.06)
        #expect(stops == 1)
        #expect(overlap.accepts("Stop."))
        #expect(!overlap.accepts("Open a browser."))
        sample(false, 0.17)
        sample(true, 0.2)
        #expect(stops == 1)
        #expect(overlap.accepts("Search my calendar instead."))
        for echo in ["Open the folder.", "Document is ready.", "Your document is ready. Open the folder.",
                     "Open the folders.", "Yes.", "Yes, go ahead.", "Send it."] {
            #expect(!overlap.accepts(echo), "\(echo)")
        }
    }

    @Test func spotifyInterruptionKeepsTheTaskAndWithdrawsOnlyItsOwnReview() {
        let request = "Play Morning Lights in Spotify."
        let correction = "No, use the live version instead."
        var overlap = ReplyOverlap(reply: "I can use the studio version or the live version in Spotify.")
        let interrupted = overlap.heard(speech: true, seconds: 0.12)
        #expect(interrupted)
        #expect(!overlap.accepts(correction))
        _ = overlap.heard(speech: true, seconds: 0.17)
        _ = overlap.heard(speech: true, seconds: 0.30)
        #expect(overlap.accepts(correction))
        for echo in ["Use the live version.", "Use the live version instead.", "Yes.", "Go ahead."] {
            #expect(!overlap.accepts(echo))
        }

        let active = OwnerWords.Moment(busy: true, taskRunning: true)
        let asking = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        let card = UUID()
        for source in [OwnerWords.Source.spoken(echoCancelled: true), .micOff(echoCancelled: true)] {
            #expect(OwnerWords.reviewedRoute(correction, from: source, at: active,
                                             heardDuring: nil, visible: nil) == .join)
            #expect(OwnerWords.reviewedRoute(correction, from: source, at: asking,
                                             heardDuring: card, visible: card) == .joinDeclining)
            let late = OwnerWords.reviewedRoute(correction, from: source, at: asking,
                                                heardDuring: card, visible: UUID())
            guard case .ignore = late else { Issue.record("The review changed"); return }
        }
        var task = TaskProgress(request)
        task.redirect([correction])
        #expect(task.goal == request + "\nOwner update: " + correction)
        #expect(task.checkpoint.contains("Spotify") && task.checkpoint.contains(correction))
    }

    @Test func stopDuringPlaybackWinsOverCorrectionsAndDelayedFinals() async {
        var overlap = ReplyOverlap(reply: "I’m looking for the studio version.")
        let interrupted = overlap.heard(speech: true, seconds: 0.12)
        #expect(interrupted && overlap.accepts("Stop."))
        var turns = Voice.TurnBuffer()
        _ = turns.consume("No, use the live version…")
        let stop = turns.holdUnlessStop("Stop.", pointing: [])
        #expect(stop == "Stop." && turns.pending.isEmpty)
        let asking = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        for source in [OwnerWords.Source.spoken(echoCancelled: true), .micOff(echoCancelled: true)] {
            #expect(OwnerWords.reviewedRoute(stop ?? "", from: source, at: asking,
                                             heardDuring: UUID(), visible: UUID()) == .stop)
        }
        let voice = Voice()
        var session = ListeningSession()
        let ticket = session.pausedForReply(wasListening: true)
        let delayed = voice.finishPending({ ("Yes.", []) }) { _, _ in Issue.record("Stale approval") }
        voice.cancel()
        session.end()
        await delayed.value
        let resumed = session.takeResume(ticket, visible: true, quitting: false)
        #expect(!resumed && !voice.midUtterance)
    }

    @Test func actualEditsInterruptPlaybackButTranscriptionDoesNot() {
        let model = CapsuleModel()
        var edits = 0
        model.onTyping = { edits += 1 }
        model.text = "Partial"
        model.editingText.wrappedValue = "Partial"
        #expect(edits == 0)
        model.editingText.wrappedValue = "Correction"
        #expect(edits == 1)
        #expect(model.text == "Correction")
    }

    @Test func modelReadinessCannotSplitTheEmergencyStop() {
        var startup = StartupEscapes()
        let time = Moment.now
        #expect(startup.holdUntil == nil)
        let first = startup.pressed(at: time)
        #expect(!first)
        #expect(startup.holdUntil == time + .seconds(Tuning.escapeTwiceWithin))
        let second = startup.pressed(at: time + .milliseconds(350))
        #expect(second)
        #expect(startup.holdUntil == nil)
        _ = startup.pressed(at: time + .seconds(2))
        let late = startup.pressed(at: time + .seconds(4))
        #expect(!late)
    }

    @Test func workingDisplayFollowsWindowInsteadOfCamera() {
        let displays = [CGRect(x: 0, y: 0, width: 1440, height: 900),
                        CGRect(x: -1920, y: 0, width: 1920, height: 1080)]
        #expect(AppDelegate.display(for: CGRect(x: -1200, y: 80, width: 800, height: 500), in: displays) == 1)
        #expect(AppDelegate.display(for: CGRect(x: -50, y: 80, width: 800, height: 500), in: displays) == 0)
        #expect(AppDelegate.display(for: CGRect(x: 2010, y: 80, width: 800, height: 500), in: displays) == nil)
    }
}
