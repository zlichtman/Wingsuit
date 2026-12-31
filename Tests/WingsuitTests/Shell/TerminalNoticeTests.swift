import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func aSpokenDecisionStaysWithTheCardThatHeardIt() throws {
        let model = CapsuleModel()
        model.visible = true
        let request = Approval(question: "Change installed software?", verb: "Run", kind: .terminal)
        let moment = OwnerWords.Moment(busy: true, taskRunning: true, approvalPending: true)
        func route(_ text: String, _ ticket: UUID?, echo: Bool = true) -> OwnerWords.Route {
            OwnerWords.reviewedRoute(text, from: .spoken(echoCancelled: echo), at: moment,
                                     heardDuring: ticket, visible: model.displayedReview)
        }
        model.presentApproval(request) { _ in }
        let id = try #require(model.displayedReview)
        #expect(route("Yes.", id) == .approve)
        #expect(route("No", id) == .decline)
        #expect(route("Yes.", id, echo: false) != .approve)
        #expect(route("Yes.", nil) != .approve)
        #expect(route("Yes, but don't upgrade.", id) != .approve)
        #expect(Voice.answerPause(after: "", moreSpeech: true) == Tuning.answerPauseWithoutWords)
        #expect(Voice.answerPause(after: "Yes.", moreSpeech: false) == Tuning.answerPause)
        #expect(Voice.answerPause(after: "Yes.", moreSpeech: true) == nil)
        #expect(Voice.answerPause(after: "Yes, but", moreSpeech: false) == nil)
        model.visible = false
        #expect(route("yes", id) != .approve)
        model.visible = true
        model.notice = "Other"
        #expect(route("yes", id) != .approve)
        model.presentApproval(request) { _ in }
        #expect(route("yes", id) != .approve)
        #expect(route("stop", id) == .stop)
        #expect(route("yes", model.displayedReview) == .approve)
        model.dismissApproval()
        #expect(route("Yes", id) != .approve)
    }

    @Test func terminalRunBelongsToTheVisibleCommand() throws {
        let model = CapsuleModel()
        model.visible = true
        let question = "Run in Terminal?\nbrew list --versions"
        let request = Approval(question: question, verb: "Run", kind: .terminal)
        var answers = [Bool]()
        model.presentApproval(request) { answers.append($0) }
        let original = try #require(model.approvalID)
        let oldRun = try #require(model.onNoticeButton)
        let oldDecline = try #require(model.onNoticeSecondButton)
        model.dismissApproval()
        #expect(model.onNoticeButton == nil && model.onNoticeSecondButton == nil)
        model.presentApproval(request) { answers.append($0) }
        #expect(model.approvalID != original)
        oldRun()
        oldDecline()
        model.visible = false
        model.onNoticeButton?()
        model.visible = true
        model.notice = "Voice is getting ready."
        model.onNoticeButton?()
        #expect(answers.isEmpty)
        model.onNoticeSecondButton?()
        #expect(answers == [false])
    }

    @Test func terminalCommandSurvivesAStyleAndVoiceStatusChange() {
        let model = CapsuleModel()
        model.visible = true
        let question = "Run in Terminal?\nls -l 'My * Files'"
        let request = Approval(question: question, verb: "Run", kind: .terminal)
        var answers = [Bool]()
        model.presentApproval(request) { answers.append($0) }
        let id = model.approvalID
        model.voiceStatus = "Voice is unavailable."
        for compact in [false, true, false] {
            model.compact = compact
            #expect(model.approvalID == id && model.notice == question)
            #expect(model.noticeNeedsClick && model.terminalNotice)
            #expect(model.noticeButton == "Run" && model.noticeSecondButton == "No")
            #expect(model.panelWidth >= CapsuleView.width + WingedLayout.padding * 2)
        }
        model.onNoticeButton?()
        #expect(answers == [true])
        model.dismissApproval()
        #expect(!model.terminalNotice && model.approvalID == nil)
    }
}
