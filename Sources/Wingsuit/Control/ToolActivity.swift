import Foundation
import WingsuitKernel

extension TaskRunner {
    /// Only log declared public goals. Do not infer a motive from a coordinate.
    static func actionPurpose(_ call: ToolCall, task: TaskRecord) -> String? {
        guard let args = TaskProgress.arguments(for: call) else { return nil }
        let goal: String
        switch args.effect {
        case "play" where args.intent == "next_track": goal = "Next track"
        case "play" where args.intent == "previous_track": goal = "Previous track"
        case "play": goal = "Start playback"
        case "pause": goal = "Pause playback"
        case "send": goal = "Send"
        case "submit": goal = "Submit"
        case "delete": goal = "Delete"
        case "purchase": goal = "Purchase"
        case "permanent_deletion": goal = "Delete permanently"
        default:
            if let intent = args.intent, AgentTools.intents.contains(intent) {
                goal = intent.prefix(1).uppercased() + intent.dropFirst().replacingOccurrences(of: "_", with: " ")
            } else if call.name == "open_app" { goal = "Bring app to front" }
            else if args.effect == "filter" { goal = "Filter results" }
            else if args.effect == "navigation" { goal = "Navigate" }
            else { return nil }
        }
        guard let item = args.item, task.parts.contains(where: { $0.id == item }) else { return goal }
        return "Part \(item) · " + goal
    }

    /// Use only bounded operation metadata. No raw field contents, tool arguments,
    /// camera observations, model reasoning or on-screen labels in the timeline.
    static func toolActivity(_ call: ToolCall, result: ToolResult?, interrupted: Bool, marks: [Executor.Mark]) -> String {
        guard let result, result.name == call.name, result.id == call.id else { return "No result" }
        let text = result.text
        if text == Executor.reviewInterrupted { return "Interrupted · Approval withdrawn before input" }
        if text == Executor.permanentDeletionBlocked { return "Skipped · Permanent deletion requires the owner" }
        if text.hasPrefix("Not done: playback control offers ") { return "Skipped · Opposite playback action available" }
        if call.name == "record_clip", text == LocalClip.reviewInterrupted {
            return "Interrupted · Recording review withdrawn"
        }
        if call.name == "save_screenshot", text == LocalScreenshot.reviewInterrupted {
            return "Interrupted · Waiting for the updated capture request"
        }
        if interrupted || text == "Stopped." { return "Stopped" }
        if text.hasPrefix("Practice:") || text.hasPrefix("Would ") { return "Preview only" }
        if text.hasPrefix("Not run: the fast model") { return "Skipped a repeated driver action" }
        if text.hasPrefix("Not run: The owner's input") || text.hasPrefix("Not run: The owner added information") ||
            text.hasPrefix("Not run: The owner's request changed") { return "Skipped · New owner input" }
        if text.hasPrefix("Not run: Finish part ") { return "Skipped · An earlier task part is still open" }
        if text.hasPrefix("Not run: one action at a time") { return "Skipped · Need a fresh view after the last action" }
        if text.hasPrefix("Not run: this action has already failed") { return "Skipped · Two attempts made no progress" }
        if text.hasPrefix("Not done: the owner used the Mac") { return "Skipped · Owner used the Mac after the last view" }
        if text.hasPrefix("Not done: the screen changed while") { return "Skipped · Target changed during review" }
        if text.hasPrefix("Not done: could not identify the target app") { return "Skipped · Couldn’t identify the target app" }
        if text.hasPrefix("Not done: the clicked search field") { return "Couldn’t verify search focus" }
        if text.hasPrefix("Not done: the screen around that spot") { return "Couldn’t verify the click target" }
        if call.name == "press_keys", let detail = cleanupActivity(text) { return detail }
        if call.name == "look_camera" {
            if text == CameraLook.reviewInterrupted { return "Interrupted · Camera review withdrawn" }
            if text == CameraLook.captureInterrupted { return "Interrupted · No camera image sent" }
            if text.hasPrefix("Not done: the camera model returned an empty") { return "Camera model returned no observation" }
            if text.hasPrefix("Not done: camera request interrupted") { return "Interrupted · Camera request stopped" }
            if text.hasPrefix("Not done: could not confirm a camera") { return "Couldn’t confirm the camera result" }
            if text.hasPrefix("Not done: camera access is off") { return "Camera access is off" }
            if text.hasPrefix("Not done: no camera frame") { return "No camera image available" }
            if text.hasPrefix("Not done: the model could not read") { return "Model couldn’t read the camera image" }
        }
        if call.name == "wait_until" {
            switch ScreenWait.Result(rawValue: text) {
            case .changed: return "Screen changed"
            case .quiet: return "Screen settled"
            case .timeout: return "Wait timed out"
            case .interrupted: return "Interrupted · Owner input during wait"
            case .unavailable: return "Lost sight of the front window"
            case nil: break
            }
        }
        if text.hasPrefix("Not run: Invalid arguments") { return "Skipped · Invalid tool arguments" }
        if text.hasPrefix("Not run: Classify event") { return "Skipped · Waiting for an owner update to be classified" }
        if call.name == "open_app" {
            if text.hasPrefix(Executor.pendingLaunch) { return "Dock clicked · App not confirmed in front" }
            if text.hasSuffix("with no window showing yet.") { return "App in front · Waiting for a window" }
            if text.contains("Use visible Finder or Spotlight controls.") { return "No matching Dock icon" }
            if text.hasPrefix("No app called ") { return "App not found" }
        }
        if call.name == "research" {
            if let issue = Research.ReadIssue.from(text) { return "Skipped · " + issue.rawValue }
            if text.hasPrefix("Not run:") {
                if text.hasPrefix("Not run: already verified") { return "Source already verified" }
                if text.hasPrefix("Not run: could not verify the research note") { return "Couldn’t display the research note" }
                if text.hasPrefix("Not run: give a specific obstacle") { return "Missing reason for unavailable source" }
                if text.hasPrefix("Not run: plan") { return "Check the source list and owner update" }
                return "Skipped · Recheck the source or current view"
            }
            if text.hasPrefix("Research ") {
                switch TaskProgress.arguments(for: call)?.operation {
                case "plan": return text.hasPrefix("Research retired") ? "Cleared the research plan" : "Updated the source list"
                case "read": return "Verified article passage"
                case "blocked": return "Marked source unavailable"
                default: break
                }
            }
        }
        if call.name == "update_task" {
            if text.wholeMatch(of: /(?:Classified event [0-9]+ as (?:add|answer)\. Recheck open work\. )?Recorded [0-9]+ ordered parts\./) != nil { return text }
            if text.hasPrefix("Classified event "), let args = TaskProgress.arguments(for: call),
               let kind = args.operation.flatMap(TaskRecord.Intent.init(rawValue:)),
               let number = text.split(separator: " ").dropFirst(2).first.flatMap({ Int($0) }) {
                return "Classified " + kind.rawValue + " · event " + String(number)
            }
            if text.hasPrefix("Not run: ") {
                // Avoid forwarding arbitrary tool text, screen contents or user data.
                let reason = text.dropFirst("Not run: ".count)
                let causes = [
                    ("classify event", "Owner update still needs classification"),
                    ("no event", "No pending owner update"),
                    ("select an open", "Missing or closed task part"),
                    ("plan needs", "Plan needs multiple new parts"),
                    ("each part", "Plan didn’t match the original request"),
                    ("that part already", "Status unchanged"),
                    ("provide observed", "Missing evidence or blocker"),
                    ("the last action", "Last action unverified"),
                    ("I couldn’t complete the edit", "An earlier text edit failed"),
                    ("I couldn’t verify the edit", "An earlier text edit is unverified"),
                    ("verify timed part", "Timed follow-up still needs verification"),
                    ("the requested time", "Timer still running"),
                    ("Check the result", "Needs a fresh view"),
                    ("look at", "Needs a fresh view")
                ]
                return "Skipped · " + (causes.first { reason.hasPrefix($0.0) }?.1 ?? "Check the event or task part")
            }
            if text.wholeMatch(of: /Part [0-9]+ is (?:todo|doing|done|blocked)\./) != nil { return text }
        }
        if text.hasPrefix("Not done:") && (text.contains("declined") || text.contains("owner said no")) { return "Declined" }
        if call.name == "type_text", !interrupted {
            if text.hasPrefix("Not run: keyboard focus changed") || text.hasPrefix("Not run: the keyboard target changed") {
                return "Skipped · Keyboard focus changed before typing"
            }
            if text.hasPrefix("Not run: a non-editable control") { return "Skipped · Focus a text field" }
            if TaskProgress.arguments(for: call)?.intent == "enter_query" {
                if text.hasPrefix("Unverified:") { return "Couldn’t verify the search text · Check results" }
                if text.hasPrefix("Not done:") { return "Couldn’t enter the search text" }
            }
        }
        switch StepReport.state(of: text, interrupted: interrupted) {
        case .interrupted: return "Interrupted"
        case .unverified: return "Couldn’t verify the result"
        case .notRun: return "Skipped"
        case .notDone: return "Couldn’t complete this step"
        case .done: break
        }
        guard let args = TaskProgress.arguments(for: call) else { return "Unrecognized proposal" }
        switch call.name {
        case "wingsuit_settings":
            if OwnSettings.settles(text), let value = args.value, args.setting == OwnSetting.composerStyle.rawValue,
               let style = ComposerStyle.displayOrder.first(where: { $0.choice == OwnSetting.composerStyle.choice(for: value) }) {
                return "Composer · " + style.title
            }
            return OwnSettings.settles(text) ? "Setting confirmed" : "Checked settings"
        case "open_app":
            if text.contains("already open and in front") { return "App already in front" }
            return text.contains("open and in front") ? "App brought to front" : "Checked the requested app"
        case "click", "drag":
            guard text.hasPrefix("Clicked ") || text.hasPrefix("Right-clicked ") || text.hasPrefix("Double-clicked ") ||
                text == "Dragged." else { return "Couldn’t verify input" }
            if let x = args.x, let y = args.y, let mark = marks.first(where: { $0.center == CGPoint(x: x, y: y) }),
               Executor.Element.markRoles.values.contains(mark.role) {
                let area = mark.area == .unknown ? "" : mark.area.rawValue.capitalized + " · "
                return "Input posted · " + area + mark.role.capitalized
            }
            let position = Executor.location(args.x, args.y) + Executor.location(args.to_x, args.to_y)
            return "Input posted" + position
        case "type_text":
            let status = text.hasPrefix("Verified:") ? "Verified" : "Attempted"
            return "\(status) · \(args.text?.count ?? 0) characters"
        case "press_keys": return (Executor.publicShortcut(args.keys)?.capitalized ?? "Key") + " · Input posted"
        case "use_app":
            let count = args.steps?.count ?? 0
            return count == 0 ? "Read an app\u{2019}s controls" : "Worked without the cursor · \(count) step\(count == 1 ? "" : "s")"
        case "scroll": return (args.dy ?? 0) < 0 ? "Scrolled up" : (args.dy ?? 0) > 0 ? "Scrolled down" : "Scrolled sideways"
        case "wait": return text.hasPrefix("Did not wait:") ? "Wait already elapsed" : "Waited for the screen"
        case "ask_owner": return text.hasPrefix("Already answered") ? "Reused the earlier answer" : "Asked for information"
        case "show": return text.hasPrefix("Shown") ? "Displayed on screen" : "Checked existing content"
        case "clear": return "Dismissed an overlay"
        case "look_closer": return "Looked closer at part of the screen"
        case "look_camera": return "Analyzed one camera image"
        case "record_clip": return "Saved a silent three-second clip"
        case "save_screenshot":
            if args.value == "notes" { return "Saved the visible notes" }
            return args.value == "region" ? "Saved the selected area" : "Saved a screenshot"
        case "done": return args.result == "incomplete" ? "Reported unfinished work" : "Proposed a final answer"
        default: return "Result returned"
        }
    }

    /// A cleanup shortcut is a proposal. Only a verified workspace receipt
    /// can say which item disappeared, even when the proposal was ⌘W.
    private static func cleanupActivity(_ text: String) -> String? {
        if text.hasPrefix("Not run: For task cleanup") { return "Skipped · Need a separate close on a fresh view" }
        if text.hasPrefix("Not done: cleanup is off") { return "Left open · Cleanup is off" }
        if text.hasPrefix("Not done: no verified temporary") { return "Left open · No verified task tab or window" }
        if text.hasPrefix("Not done: could not verify safe cleanup") { return "Couldn’t verify safe cleanup" }
        let verified = text.hasPrefix("Verified: ")
        let prefix = verified ? "Verified: " : "Not done: "
        guard text.hasPrefix(prefix), let receipt = TaskWorkspace.Receipt(rawValue: String(text.dropFirst(prefix.count))) else { return nil }
        switch receipt {
        case .tab, .window, .hidden, .restored: return verified ? receipt.rawValue : nil
        case .kept, .input, .edited, .unverified: return verified ? nil : receipt.rawValue
        }
    }
}
