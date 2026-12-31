import Foundation
import WingsuitKernel

/// What the model is told with each new picture besides its tools' own results: how old the
/// picture is, how long its last reply took, and what became of each command since its last
/// picture. A few short lines, written once into the step's results and never changed after
/// (Claude's transcript only grows). They go first in the same block as `TaskProgress`'s
/// reminder, and say nothing the reminder or the results already say in full.
enum StepReport {
    /// "At 12.6 s into the task: this picture was taken 0.3 s ago; your last reply took 0.9 s."
    /// `pictured` is false when no new picture goes with the results (a model on this Mac whose
    /// screen did not change gets only the list of controls read from it).
    static func timing(taskTime: Double, pictureAge: Double, lastReply: Double?, pictured: Bool = true) -> String {
        var line = "At \(tenths(taskTime)) s into the task: "
        line += pictured ? "this picture was taken \(tenths(pictureAge)) s ago" : "the screen was read \(tenths(pictureAge)) s ago"
        if let lastReply { line += "; your last reply took \(tenths(lastReply)) s" }
        return line + "."
    }

    // MARK: - Waiting

    /// How long a model's `wait` still has to run: it asked for `asked` seconds counted from when
    /// its picture was taken, and `sincePicture` seconds have passed since (its reply, the checks).
    /// Never negative; the ask is held to 0 to `Tuning.waitLongest` seconds.
    static func waitLeft(asked: Double, sincePicture: Double) -> Double {
        let wanted = min(max(asked, 0), Tuning.waitLongest)
        return max(0, wanted - max(0, sincePicture))
    }

    /// What the wait tool says it did: "Waited 0.2 s; 0.8 s had already passed while you replied."
    static func waitResult(waited: Double, sincePicture: Double) -> String {
        if waited <= 0 {
            return "Did not wait: \(tenths(sincePicture)) s had already passed since your picture while you replied."
        }
        return "Waited \(tenths(waited)) s; \(tenths(sincePicture)) s had already passed while you replied."
    }

    // MARK: - Commands

    /// What became of one tool call of the model's last reply.
    enum State: Equatable {
        /// Carried out (or, in Practice, described).
        case done
        /// Checked and refused; its result says why.
        case notDone
        /// Never begun: a second action in one reply, or the owner's words came first.
        case notRun
        /// Carried out, but the app did not confirm it; its result says what to check.
        case unverified
        /// Begun and cut short; its result says how far it got.
        case interrupted

        var words: String {
            switch self {
            case .done: "done"
            case .notDone: "not done"
            case .notRun: "not run"
            case .unverified: "unverified"
            case .interrupted: "interrupted"
            }
        }
    }

    /// Updating the plan leaves the observation intact. A rejected update,
    /// overlay change, owner response or previous desktop action does not.
    static func onlyBookkeeping(_ results: some Collection<ToolResult>) -> Bool {
        results.allSatisfy { $0.name == "update_task" && !$0.text.isEmpty &&
            StepReport.state(of: $0.text, interrupted: false) == .done }
    }

    /// The planner can update its plan before a navigation proposal. Keep
    /// the receipt paired with the actual action, never a plan or a sibling.
    static func navigationReceipt(for action: ToolCall, in results: [ToolResult]) -> ToolResult? {
        guard action.name == "open_app" || action.name == "click",
              let last = results.last, last.id == action.id, last.name == action.name,
              onlyBookkeeping(results.dropLast()) else { return nil }
        return last
    }

    /// The state of a call from its result, and whether the executor said it was cut short.
    static func state(of result: String, interrupted: Bool) -> State {
        if interrupted || result.hasPrefix("Interrupted") { return .interrupted }
        if result.hasPrefix("Not run") { return .notRun }
        if result.hasPrefix("Unverified") { return .unverified }
        let refusals = ["Not ", "No ", "There is no ", "Nothing to ", "Choose a different "]
        // "Safari did not open: …" is a failure; "Did not wait: …" only says the time was up.
        let failed = refusals.contains(where: result.hasPrefix) || result.contains(" did not open")
        return failed ? .notDone : .done
    }

    /// One line naming each command and what became of it, in order: "Commands since your last
    /// picture: click done; type_text not run." `done` is left out (its own result says whether
    /// the task finished). Nil when there is nothing to name.
    static func commands(_ commands: [(name: String, state: State)]) -> String? {
        let named = commands.filter { $0.name != "done" }
        guard !named.isEmpty else { return nil }
        return "Commands since your last picture: " + named.map { "\($0.name) \($0.state.words)" }.joined(separator: "; ") + "."
    }

    /// One decimal place, the way every time is given to the model.
    static func tenths(_ seconds: Double) -> String {
        String(format: "%.1f", max(0, seconds))
    }
}
