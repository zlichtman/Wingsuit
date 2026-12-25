import Foundation
import WingsuitKernel
@testable import Wingsuit

extension Voice {
    static func checkTurns() {
        func check(_ label: String, _ result: Bool) {
            WingsuitTests.check(label, result)
        }
        check("normal speech waits for a conversational pause", pause(after: "Open Mail.") == Tuning.conversationalPause)
        check("continuation punctuation gets a longer pause", ["Can you...", "Can you…", "I meant,"]
            .allSatisfy { pause(after: $0) == Tuning.turnPauseUnfinished })
        var turns = TurnBuffer()
        check("an incomplete phrase is held", turns.consume("Can you...").isEmpty)
        check("silence does not submit or lose a prefix", turns.consume("").isEmpty && turns.pending == "Can you")
        check("the next turn finishes the request", turns.consume("open Mail.") == "Can you open Mail.")
        _ = turns.consume("Could you…")
        check("restarted sentence has one prefix", turns.consume("Could you play music?") == "Could you play music?")
        _ = turns.consume("Can you…")
        check("Stop overrides a partial request", turns.consume("Stop.") == "Stop." && turns.pending.isEmpty)
        _ = turns.consume("Please send this to…")
        check("manual stop keeps the last words", turns.consume("Sam.", manual: true) == "Please send this to Sam.")
        check("manual stop sends an unfinished request", turns.consume("Open Safari and…", manual: true) == "Open Safari and…")
        check("a trailing request is held, then sent when the mic goes off",
              turns.consume("Open Safari and…").isEmpty && turns.pending == "Open Safari and" &&
              turns.consume("", manual: true) == "Open Safari and" && turns.pending.isEmpty)
        _ = turns.consume("Can you…")
        check("Wingsuit, stop overrides a held request", turns.consume("Wingsuit, stop.") == "Wingsuit, stop." && turns.pending.isEmpty)
        check("an unpunctuated final is delivered after the longer pause",
              pause(after: "Can you open") == Tuning.turnPauseUnpunctuated &&
              turns.consume("Can you open") == "Can you open" && turns.pending.isEmpty)
        check("an incomplete approval is held for the rest of the sentence",
              turns.consume("Yes,").isEmpty && turns.consume("but check it.") == "Yes but check it.")
        // Turning the microphone off sends what was left through the same route as a finished
        // turn (`OwnerWords.route`, which AppDelegate follows).
        let task = OwnerWords.Moment(busy: true, taskRunning: true)
        let micOff = OwnerWords.Source.micOff(echoCancelled: true)
        check("fillers left when the mic goes off are dropped during a task", ["Hmm.", "Yeah, yeah."].allSatisfy {
            if case .ignore = OwnerWords.route(turns.consume($0, manual: true), from: micOff, at: task) { true } else { false }
        })
        check("a one-word correction left when the mic goes off joins the running task",
              OwnerWords.route(turns.consume("Blue.", manual: true), from: micOff, at: task) == .join)
        check("a yes left when the mic goes off answers the approval on screen",
              OwnerWords.route(turns.consume("Yes, go ahead.", manual: true), from: micOff,
                               at: OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)) == .approve)
        check("an affirmative sound left when the mic goes off still answers a model question",
              OwnerWords.route(turns.consume("Mhm.", manual: true), from: micOff,
                               at: OwnerWords.Moment(busy: true, taskRunning: true, questionPending: true)) == .answer)
        check("one word left when the mic goes off with nothing under way is a request",
              OwnerWords.route(turns.consume("Spotify.", manual: true), from: micOff, at: OwnerWords.Moment()) == .start)
        SpokenTurn.check()
        OwnerWords.check()
    }

    /// What the owner pointed at travels with their words: a held prefix keeps it until the
    /// sentence is finished, a sentence said again whole keeps only its own, and a stop drops it.
    static func checkPointing() {
        func check(_ label: String, _ result: Bool) {
            WingsuitTests.check(label, result)
        }
        let this = Pointing(word: "this", time: 0.4, point: CGPoint(x: 100, y: 100), target: "over the button \u{201C}A\u{201D} in Finder")
        let there = Pointing(word: "there", time: 1.2, point: CGPoint(x: 600, y: 300), target: "in Finder")
        var turns = TurnBuffer()
        check("pointing waits with a held prefix",
              turns.consume("Can you move this...", pointing: [this]).isEmpty && turns.pendingPointing == [this])
        check("pointing joins the finished request in order",
              turns.consume("over there.", pointing: [there]) == "Can you move this over there." && turns.consumedPointing == [this, there])
        _ = turns.consume("Can you move this...", pointing: [this])
        check("a sentence said again whole keeps only its own pointing",
              turns.consume("Can you move this over there.", pointing: [there]) == "Can you move this over there."
                && turns.consumedPointing == [there])
        _ = turns.consume("Can you move this...", pointing: [this])
        check("a stop drops held pointing", turns.consume("Stop.") == "Stop." && turns.consumedPointing.isEmpty && turns.pendingPointing.isEmpty)
    }
}

extension SpokenTurn {
    static func check() {
        func check(_ label: String, _ result: Bool) {
            WingsuitTests.check("spoken turns: \(label)", result)
        }
        check("stop gets through in every form", ["Stop.", "stop it", "Wingsuit, stop.", "Okay, stop please.", "Stop, stop!",
                                                  "Never mind.", "Cancel that."].allSatisfy {
            of($0, taskRunning: true, questionPending: false) == .stop && of($0, taskRunning: true, questionPending: true) == .stop
        })
        check("stop words inside a request are not a stop", !isStop("Stop the music and open Mail") && !isStop("Don't stop") &&
              !isStop("It never stops.") && !isStop("Stop. Open Mail instead."))
        check("a stop said last ends what came before", isStop("Open Safari and search. Stop.") && isStop("Wingsuit stops."))
        check("without echo cancellation, a lone word during a task is dropped", ["Yeah.", "Next.", "Safari.", "Baby!", "No."].allSatisfy {
            of($0, taskRunning: true, questionPending: false) == .ignore
        })
        check("a sung filler line during a task is dropped", ["Yeah, yeah, yeah.", "Oh oh oh", "La la la la.", "No, no, no."].allSatisfy {
            of($0, taskRunning: true, questionPending: false) == .ignore
        })
        check("a correction during a task joins it", ["Make it bigger.", "Not that one.", "The blue one.", "Use Safari instead."].allSatisfy {
            of($0, taskRunning: true, questionPending: false) == .request
        })
        check("one word answers the model's question", of("Spotify.", taskRunning: true, questionPending: true) == .answer &&
              of("Um.", taskRunning: true, questionPending: true) == .ignore)
        check("a yeah or mhm answers the model's question; hesitation and sung sounds do not",
              ["Yeah.", "Yea.", "Mhm.", "Yeah, yeah."].allSatisfy { of($0, taskRunning: true, questionPending: true) == .answer } &&
              ["Um.", "Hmm.", "Uh, er.", "La la la.", "Oh."].allSatisfy { of($0, taskRunning: true, questionPending: true) == .ignore })
        check("the model's question takes a yes as information, never as an approval",
              of("Yes, go ahead.", taskRunning: true, questionPending: true) == .answer)
        check("a yes said with no approval on screen never approves", of("Yes.", taskRunning: true, questionPending: false) == .ignore &&
              of("Yes, do it.", taskRunning: true, questionPending: false) == .request)
        func asked(_ text: String, echo: Bool = true) -> SpokenTurn {
            of(text, taskRunning: true, questionPending: false, approvalPending: true, echoCancelled: echo)
        }
        check("while Wingsuit asks, a clear yes approves", ["Yes.", "Yes, do it.", "Go ahead.", "Send it.", "Yes, go do that.",
                                                           "Okay, yes please.", "Yes, yes.", "Yep, send it.", "Do it.",
                                                           "Yeah, go ahead.", "Yeah, do it.", "Yeah, send it.", "Sure, go ahead.",
                                                           "Okay, go ahead.", "Um, yes.", "Yeah, yeah, go ahead."].allSatisfy {
            asked($0) == .approve
        })
        check("while Wingsuit asks, a clear no declines", ["No.", "Don't.", "Not now.", "No, not now.", "No thanks.",
                                                          "No, don't do it.", "Nope."].allSatisfy {
            asked($0) == .decline
        })
        check("while Wingsuit asks, stop still stops everything", asked("Stop.") == .stop && asked("Wingsuit, stop.") == .stop)
        // Common ways to say yes and no.
        check("while Wingsuit asks, any plain yes approves", ["Yeah.", "Yeah, yeah, yeah.", "Okay.", "Mhm.", "Sure.", "Sure thing.",
                                                              "Oh, yes!", "Yep.", "Sounds good.", "Go for it."].allSatisfy { asked($0) == .approve })
        check("while Wingsuit asks, any plain no declines", ["Nah.", "Nope, don't.", "Not yet."].allSatisfy { asked($0) == .decline })
        check("while Wingsuit asks, nothing else answers it", ["Hold me, baby.", "Oh yes, baby.",
                                                              "Yes, but first check the date.", "Go ahead and open Mail.",
                                                              "Yes?", "No, go ahead.", "Sure, why not?"].allSatisfy {
            ![.approve, .decline].contains(asked($0))
        })
        check("without echo cancellation, speech never answers an approval",
              ["Yes.", "Go ahead.", "No.", "Not now."].allSatisfy { asked($0, echo: false) == .ignore })
        check("a typed yes or no answers the same way", approvalAnswer("yes") == true && approvalAnswer("go ahead") == true &&
              approvalAnswer("no") == false && approvalAnswer("not now") == false && approvalAnswer("Find the meeting") == nil)
        check("cancel it is not a stop", !isStop("Cancel it.") && !isStop("Find the meeting. Cancel it."))
        check("typed text stops only when all of it is the stop", isStop("Stop.", lastSentence: false) &&
              isStop("Cancel that.", lastSentence: false) && !isStop("Find the meeting. Cancel that.", lastSentence: false) &&
              isStop("Find the meeting. Cancel that."))
        check("idle, turning the mic off sends what was left, one word or more; fillers alone do not go",
              ["Spotify.", "Weather?", "Calculator.", "Open Mail."].allSatisfy {
                  of($0, taskRunning: false, questionPending: false, micOff: true) == .request
              } && of("Um.", taskRunning: false, questionPending: false, micOff: true) == .ignore)
        check("without echo cancellation, turning the mic off during a task still drops a lone word", ["Baby!", "Yeah, yeah."].allSatisfy {
            of($0, taskRunning: true, questionPending: false, micOff: true) == .ignore
        })
        check("idle: short commands and requests start, noise does not",
              of("Pause.", taskRunning: false, questionPending: false, echoCancelled: true) == .request &&
              of("Open Mail.", taskRunning: false, questionPending: false) == .request &&
              of("Thanks.", taskRunning: false, questionPending: false) == .ignore &&
              of("Oh yeah.", taskRunning: false, questionPending: false) == .ignore)
        check("apostrophes keep a word whole", words("Don\u{2019}t open it") == ["don't", "open", "it"])
    }
}
