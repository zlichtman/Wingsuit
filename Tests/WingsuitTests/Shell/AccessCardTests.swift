import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func closingTheCardOnlyDeclinesItsOwnDecision() {
        let model = CapsuleModel()
        model.visible = true
        model.compact = true
        model.listening = true
        var actions = 0
        let message = "No model is selected."
        model.notice = message
        model.noticeButton = "Choose"
        model.onNoticeButton = { actions += 1 }
        let old = model.noticeID
        model.notice = message
        model.closeNotice(old)
        #expect(model.notice != nil)
        model.closeNotice(model.noticeID)
        #expect(model.notice == nil && model.noticeButton == nil && model.onNoticeButton == nil)
        #expect(model.visible && model.listening)

        model.presentAccess(.screen, message: "Screen access", button: "Allow") { actions += 1 }
        model.closeNotice(model.noticeID)
        #expect(model.access == nil && model.notice == nil && actions == 0)
        var skipped = false
        model.awaitingInformation = true
        model.notice = "Which draft?"
        model.onNoticeSecondButton = { skipped = true }
        model.closeNotice(model.noticeID)
        #expect(skipped)
        model.awaitingInformation = false

        var answers = [Bool]()
        let review = Approval(question: "Send draft?", verb: "Send", kind: .sending)
        model.presentApproval(review) { answers.append($0) }
        let prior = model.noticeID
        model.presentApproval(review) { answers.append($0) }
        model.closeNotice(prior)
        #expect(answers.isEmpty && model.displayedReview != nil)
        model.closeNotice(model.noticeID)
        #expect(answers == [false])
    }

    @Test func permissionCardsCannotAnswerOrReplaceAReview() throws {
        let model = CapsuleModel()
        model.visible = true
        var actions = 0
        model.presentAccess(.screen, message: "See the screen", button: "Allow") { actions += 1 }
        #expect(model.noticeButton == "Allow")
        let stale = model.onNoticeButton
        #expect(model.displayedReview == nil && model.decisionVisible)
        let loading = LMStudioBarLine()
        loading.sight = model.notice
        loading.show("Loading", on: model, asking: false)
        #expect(model.access == .screen && model.noticeSecondButton == "No")
        model.onNoticeSecondButton?()
        loading.show(nil, on: model, asking: false)
        #expect(model.notice == nil && model.access == nil && model.onNoticeButton == nil)
        model.presentAccess(.microphone, message: "Speak", button: "Open Settings") { actions += 1 }
        #expect(model.noticeButton == "Open Settings")
        stale?()
        #expect(actions == 0)
        model.onNoticeButton?()
        #expect(actions == 1)
        model.presentApproval(Approval(question: "Send?", verb: "Send", kind: .sending)) { _ in }
        let id = try #require(model.displayedReview)
        model.presentAccess(.permissions, message: "Mac permissions", button: "Open Settings") {}
        #expect(model.access == nil && model.displayedReview == id && model.noticeButton == "Send")
        model.dismissAccess()
        #expect(model.displayedReview == id)
        model.dismissApproval()
        #expect(!model.decisionVisible)
        var edits = 0
        model.onTyping = { edits += 1 }
        model.text = "transcript"
        #expect(edits == 0)
        model.editingText.wrappedValue = "typed correction"
        #expect(edits == 1)
    }

}
