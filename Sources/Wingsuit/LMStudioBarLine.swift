import Foundation

/// LM Studio's line under the bar ("Starting LM Studio…", "Loading Sample Vision 24B (18 GB)…").
/// It may go over the line that says what Wingsuit can see (`sight`), which comes back when LM
/// Studio is done: picking a model and opening the bar both show that line just before the load
/// starts, and a load can take 14 s or more. It never goes over a question, a problem or any
/// other notice.
@MainActor
final class LMStudioBarLine {
    /// LM Studio's line under the bar now, or nil.
    private(set) var line: String?
    /// The sight line as last shown ("Pictures of your screen stay on this Mac.").
    var sight: String?
    /// The sight line this went over, with its button, to put back afterwards.
    private var covered: (notice: String, button: String?, action: (() -> Void)?)?

    /// Shows `next` under `bar`, or takes LM Studio's line away when `next` is nil. While the
    /// owner is being asked something (`asking`), the question keeps the line.
    func show(_ next: String?, on bar: CapsuleModel, asking: Bool) {
        if bar.access != nil {
            // A load status cannot displace a permission decision or revive
            // its callbacks after the owner dismisses it.
            covered = nil
            line = nil
            return
        }
        if let next {
            guard !asking else { return }
            if bar.notice == nil {
                // The bar was cleared since (a new request): nothing to put back.
                covered = nil
            } else if bar.notice == line {
                // Its own line, moving on ("Starting…" to "Loading…").
            } else if let shown = bar.notice, shown == sight {
                covered = (shown, bar.noticeButton, bar.onNoticeButton)
            } else {
                return
            }
            bar.notice = next
            bar.noticeButton = nil
            bar.noticeSecondButton = nil
        } else {
            if let line, bar.notice == line {
                bar.notice = covered?.notice
                bar.noticeButton = covered?.button
                bar.onNoticeButton = covered?.action
            }
            covered = nil
        }
        line = next
    }
}
