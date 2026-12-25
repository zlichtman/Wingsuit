import Foundation
import Testing
import WingsuitKernel

extension AllChecks {
    /// The per-step record (N2): History's line about a step is written from it, word for word
    /// as before.
    @Suite struct StepRecordChecks {
        /// TaskRunner's `Step.timings` as it was before the record existed, kept here unchanged
        /// as the reference.
        private struct OldStep {
            let sent: Moment
            var firstByte: Moment?, parsed: Moment?, posted: Moment?, settled: Moment?, ended: Moment?
            var actingTime: Double = 0
            var looking: Double = 0
            var replyTook: Double? { ended.map { max(0, ($0 - sent).seconds - actingTime) } }
            var timings: String {
                func since(_ moment: Moment?) -> String {
                    moment.map { String(format: "%.2f s", ($0 - sent).seconds) } ?? "\u{2014}"
                }
                let spent = String(format: "looking %.2f s, model %.2f s, acting %.2f s", looking, replyTook ?? 0, actingTime)
                return "step: \(spent); timings: first byte \(since(firstByte)), call parsed \(since(parsed)), reply ended \(since(ended)), action posted \(since(posted)), screen settled \(since(settled))"
            }
            var record: StepRecord {
                func since(_ moment: Moment?) -> Double? { moment.map { ($0 - sent).seconds } }
                return StepRecord(time: Date(), task: "t", step: 1, model: "m", provider: "local", looking: looking,
                                  firstByte: since(firstByte), callParsed: since(parsed), replyEnded: since(ended),
                                  actionPosted: since(posted), screenSettled: since(settled), acting: actingTime, pictureBytes: 0)
            }
        }

        @Test func historyLineIsUnchanged() {
            let sent = Moment.now
            func at(_ seconds: Double) -> Moment { sent + .milliseconds(Int(seconds * 1000)) }
            let steps = [
                OldStep(sent: sent, firstByte: at(0.41), parsed: at(1.2), posted: at(1.6), settled: at(2.9), ended: at(2.29),
                        actingTime: 0.44, looking: 0.31),
                OldStep(sent: sent, firstByte: at(0.38), parsed: nil, posted: nil, settled: nil, ended: at(3.127), looking: 1.005),
                OldStep(sent: sent, firstByte: nil, parsed: nil, posted: nil, settled: nil, ended: nil, looking: 0),
                // Acting longer than the reply: the model's time is never below zero.
                OldStep(sent: sent, firstByte: at(0.2), parsed: at(0.3), posted: at(0.5), settled: at(4), ended: at(0.9),
                        actingTime: 2.5, looking: 12.345),
            ]
            check("a step's History line is written from its record, word for word",
                  steps.allSatisfy { $0.record.historyLine == $0.timings })
        }
    }
}
