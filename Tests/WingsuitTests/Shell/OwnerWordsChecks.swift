import AppKit
import WingsuitKernel
@testable import Wingsuit

extension OwnerWords {
    @MainActor
    static func check() {
        func check(_ label: String, _ result: Bool) {
            WingsuitTests.check("owner's words: \(label)", result)
        }
        let idle = Moment()
        let task = Moment(busy: true, taskRunning: true)
        let asking = Moment(busy: true, taskRunning: true, approvalPending: true)
        let question = Moment(busy: true, taskRunning: true, questionPending: true)
        let heard = Source.spoken(echoCancelled: true)
        let typedByHand = Source.typed(byOwnersHand: true)
        func ignored(_ route: Route) -> Bool { if case .ignore = route { true } else { false } }

        check("while Wingsuit asks, a spoken yes or no answers it", route("Yeah, go ahead.", from: heard, at: asking) == .approve &&
              route("Not now.", from: heard, at: asking) == .decline)
        let card = UUID()
        let change = "Use the other account."
        for source in [heard, .micOff(echoCancelled: true)] {
            func during(_ text: String, _ heardDuring: UUID?, visible: UUID?, at moment: Moment) -> Route {
                reviewedRoute(text, from: source, at: moment, heardDuring: heardDuring, visible: visible)
            }
            check("a spoken revision withdraws the review that heard it",
                  during(change, card, visible: card, at: asking) == .joinDeclining)
            check("speech from before the review can neither approve nor withdraw it",
                  ignored(during("Yes.", nil, visible: card, at: asking)) &&
                  during(change, nil, visible: card, at: asking) == .joinAfterAction)
            check("speech for a past review cannot act on a new one or start another task",
                  ignored(during(change, card, visible: UUID(), at: asking)) &&
                  ignored(during(change, card, visible: nil, at: idle)) &&
                  ignored(during("Yes.", card, visible: nil, at: question)) &&
                  during("Stop.", card, visible: nil, at: task) == .stop)
        }
        check("without echo cancellation a revision waits for a separate decision",
              reviewedRoute(change, from: .spoken(echoCancelled: false), at: asking,
                            heardDuring: card, visible: card) == .joinAfterAction)
        check("while Wingsuit asks, a lone sound is dropped and says how to answer",
              route("Um.", from: heard, at: asking) == .ignore(note: "heard while Wingsuit asked, not used (not an answer to the question): Um.",
                                                             hint: sayYesOrNo))
        check("without echo cancellation a spoken yes does nothing, and says to click",
              route("Yes.", from: .spoken(echoCancelled: false), at: asking) ==
                .ignore(note: "heard while Wingsuit asked, not used (echo cancellation is off, so only a click or typing answers): Yes.", hint: echoIsOff))
        check("a yes left when the mic goes off never takes the typed path",
              ignored(route("Yes.", from: .micOff(echoCancelled: false), at: asking)) &&
              route("Yes.", from: .micOff(echoCancelled: true), at: asking) == .approve)
        check("a typed yes or no answers only when sent by the owner's own Return or click",
              route("yes", from: typedByHand, at: asking) == .approve && route("no", from: typedByHand, at: asking) == .decline &&
              route("yes", from: .typed(byOwnersHand: false), at: asking) ==
                .ignore(note: "typed while Wingsuit asked, not used (not sent by the owner's own Return or click): yes", hint: clickToAnswer) &&
              ignored(route("no", from: .typed(byOwnersHand: false), at: asking)))
        check("anything else typed while Wingsuit asks is a revision: it joins and turns the question down",
              route("Send it to Sam instead", from: typedByHand, at: asking) == .joinDeclining &&
              route("Send it to Sam instead", from: .typed(byOwnersHand: false), at: asking) == .joinDeclining)
        check("stop stops, typed or said, also while Wingsuit asks",
              route("Stop.", from: heard, at: asking) == .stop && route("stop", from: typedByHand, at: asking) == .stop &&
              route("Stop.", from: .micOff(echoCancelled: false), at: task) == .stop)
        check("the model's question takes words as an answer, never as an approval",
              route("Yes, go ahead.", from: heard, at: question) == .answer && route("yes", from: typedByHand, at: question) == .answer &&
              route("Mhm.", from: heard, at: question) == .answer)
        check("short corrections join during a task when echo cancellation is on",
              route("Make it bigger.", from: heard, at: task) == .join && route("Make it bigger", from: typedByHand, at: task) == .join &&
              route("Bigger.", from: heard, at: task) == .join &&
              route("Bigger.", from: .micOff(echoCancelled: true), at: task) == .join &&
              ignored(route("Bigger.", from: .spoken(echoCancelled: false), at: task)))
        check("a finished turn can start a request with a single word",
              route("Spotify.", from: .micOff(echoCancelled: false), at: idle) == .start &&
              route("Spotify.", from: heard, at: idle) == .start &&
              route("Open Mail.", from: heard, at: idle) == .start && route("Spotify", from: typedByHand, at: idle) == .start)
        check("a yes with no question on screen never approves", ![.approve, .decline].contains(route("Yes.", from: heard, at: task)) &&
              ![.approve, .decline].contains(route("yes", from: typedByHand, at: task)))

        // The typed answer is held to the approval buttons' standard. A real key or click can
        // only come from the owner's hands, so here only the refusals are checked.
        let asked = Date().addingTimeInterval(-5)
        let bar = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: true)
        let returnKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bar.windowNumber,
                                         context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
        let posted = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 36, keyDown: true)
            .flatMap { NSEvent(cgEvent: $0) }
        check("a typed answer with no Return or click from the keyboard or mouse never counts",
              !sentByOwnersHand(nil, bar: bar, askedAt: asked) && !sentByOwnersHand(returnKey, bar: bar, askedAt: asked) &&
              !sentByOwnersHand(posted, bar: bar, askedAt: asked) && !sentByOwnersHand(returnKey, bar: nil, askedAt: asked))
        print("note: not checked offline: a real Return or click in the bar answering an approval")
    }
}
