import AppKit
import ApplicationServices
import Carbon.HIToolbox
import WingsuitKernel

/// A picture of one display as the model saw it, with what is needed to turn the model's pixel
/// coordinates back into points on the screen.
struct Sighting: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    /// The display's frame in AppKit's global points (origin bottom left).
    let frame: CGRect
    /// Picture pixels per point.
    let scale: CGFloat
    let image: CGImage
    let jpeg: Data
    /// When the picture was taken, on the monotonic clock every step time is measured with.
    let capturedAt: Moment
    /// Set by the actual single-app capture filter. Full-display and synthetic images have no PID.
    var capturedFrontPID: pid_t? = nil
    /// The keyboard owner at capture time. Never use this to authorize OCR.
    var observedAppPID: pid_t? = nil

    func stillTargets(_ pid: pid_t?) -> Bool {
        guard let expected = capturedFrontPID ?? observedAppPID, expected > 0 else { return false }
        return expected == pid
    }

    var pixelSize: CGSize { CGSize(width: image.width, height: image.height) }

    /// A point of the picture, in AppKit's global points.
    func appKitPoint(_ pixel: CGPoint) -> CGPoint {
        CGPoint(x: frame.minX + pixel.x / scale, y: frame.maxY - pixel.y / scale)
    }

    /// A point in AppKit's global points as a pixel of the picture, rounded; nil when it is not
    /// on this display.
    func pixel(_ point: CGPoint) -> CGPoint? {
        let pixel = CGPoint(x: ((point.x - frame.minX) * scale).rounded(), y: ((frame.maxY - point.y) * scale).rounded())
        return contains(pixel) ? pixel : nil
    }

    func contains(_ pixel: CGPoint) -> Bool {
        pixel.x >= 0 && pixel.y >= 0 && pixel.x < pixelSize.width && pixel.y < pixelSize.height
    }
}

/// The arguments any tool may carry.
struct ActionArguments: Decodable {
    var name: String?
    var x: Double?
    var y: Double?
    var to_x: Double?
    var to_y: Double?
    var button: String?
    var clicks: Int?
    var effect: String?
    var intent: String?
    var text: String?
    var keys: String?
    var requested_command: String?
    var next_control: String?
    var item: Int?
    var parts: [String]?
    var sources: [String]?
    var fact: String?
    var workspace: String?
    var operation: String?
    var event: Int?
    var evidence: String?
    var condition: String?
    var quiet_seconds: Double?
    var follow_up: String?
    var destination: String?
    var dx: Double?
    var dy: Double?
    var seconds: Double?
    var question: String?
    var missing: String?
    var result: String?
    var message: String?
    var html: String?
    var kind: String?
    var color: String?
    var purpose: String?
    var labels: [String]?
    var values: [Double]?
    var unit: String?
    var width: Double?
    var height: Double?
    var id: String?
    /// `wingsuit_settings`: which of Wingsuit's own settings, and its new value.
    var setting: String?
    var value: String?
}

/// Carries out one action on the Mac, after checking it is still the right thing to do: the spot
/// is on screen and not Wingsuit's own bar, the screen there has not changed since the model
/// looked, the app is not one that is the owner's alone and macOS lets Wingsuit control it, no
/// password or secret goes into a field, and the owner approves anything that sends, submits,
/// buys, deletes or posts. Every event it posts carries this launch's tag, so the owner's own
/// clicks and keys can be told apart and pause the task.
@MainActor
final class Executor {
    /// Marks events Wingsuit posts: a random number drawn once per launch, so no other program can
    /// know it in advance and pass its events off as Wingsuit's.
    nonisolated static let tag: Int64 = Int64.random(in: 1...Int64.max)
    /// Until when events seen in other apps are taken to be Wingsuit's own, in case the tag does
    /// not survive the trip: a moment after each event it posts.
    static var ownEventsUntil = Date.distantPast
    /// How long that moment is. Short, so an owner's click right after one of Wingsuit's is
    /// still seen as theirs.
    static let ownEventWindow: TimeInterval = 0.15
    /// When Wingsuit first posted an event in the current step, for the step timings in History.
    static var lastPostedAt: Moment?
    /// True while Wingsuit has the owner's pointer (from its first pointer event until the
    /// pointer is back where the owner left it): where the pointer is then is Wingsuit's spot,
    /// so voice pointing does not take it for where the owner pointed.
    private(set) static var holdsPointer = false

    /// Whether an event is one Wingsuit posted: it carries this launch's tag and it came from this
    /// process. The tag alone never counts, since another process could copy it.
    nonisolated static func isOwn(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == tag
            && event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }

    /// Only the global activity monitor ignores input addressed to our own
    /// windows. A physical click on an approval is still owner input there.
    /// An unknown destination remains external, even over a floating panel.
    nonisolated static func isWingsuitInteraction(_ event: CGEvent) -> Bool {
        isOwn(event) || event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(getpid())
    }

    /// Whether an event came from the keyboard, mouse or trackpad itself rather than from a
    /// program: only the hardware's events carry the HID system's state. Wingsuit posts from a
    /// private source, so such an event is the owner's even in the moment after one of
    /// Wingsuit's own, and the owner's keys are seen while Wingsuit types.
    nonisolated static func isFromHardware(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
    }

    /// Describes actions without performing them: self-tests, and the owner's Practice setting,
    /// where the cursor still shows each action but nothing is posted.
    var dryRun = false
    /// Set only by the control self-test, together with `dryRun`: whatever app is in front on the
    /// Mac while the test runs (Wingsuit's own Settings, a notification banner, a terminal) does
    /// not count as the app an action lands in, so the test does not depend on what is on screen.
    /// The rules for apps that are the owner's alone are checked on their own (`isOwnersAlone`).
    var selfTestIgnoresAppInFront = false
    var cursor: AgentCursor?
    /// Wingsuit's own windows that must never be clicked (the composer), AppKit global frames.
    var ownWindows: () -> [CGRect] = { [] }
    /// Wingsuit's Settings window while it shows: its frame (AppKit global), its window number,
    /// and whether the page showing is one of the owner's.
    var settingsWindow: () -> (frame: CGRect, number: Int, ownersPage: Bool)? = { nil }
    var controlMode: () -> ControlSetting = { .active }
    /// The command line Wingsuit has typed into a terminal and not yet run, with the app it is in.
    /// It is what the owner is shown before Return runs it.
    private var typedCommand: (prompt: TerminalPrompt, line: String, verified: Bool)?
    /// The next query belongs to the search field we actually clicked. A wait or Select All
    /// can intervene without authorizing an edit in whatever happens to be focused later.
    private var clickedSearch: SearchTarget?
    private static let searchMoved = "Not done: the clicked search field could not be verified. Click the intended field and check focus again."
    /// Only for associating an edit result with its field inside this task. Never serialized.
    private(set) var lastWriteTarget: AXUIElement?
    /// Evidence for a follow-up navigation hint, never inferred from a display string.
    /// The runner still has to see a changed view in this process before acting.
    private var lastNavigation: (label: String, pid: pid_t, webLink: Bool)?
    var lastNavigationLabel: String? { lastNavigation?.label }
    var lastNavigationPID: pid_t? { lastNavigation?.pid }
    var followedWebLink: Bool { lastNavigation?.webLink == true }
    /// A review can disappear while the owner changes the task. Only an
    /// affirmative answer permits the executor to revalidate the target.
    enum ApprovalOutcome: String, Sendable { case approved, declined, withdrawn }
    nonisolated static let reviewInterrupted = "Not run: action review interrupted. Recheck the current request and target before proposing another action."
    nonisolated static let permanentDeletionBlocked = "Not done: permanent deletion needs a direct click on a visible control in the active app. No input was posted."
    var approve: (Approval) async -> ApprovalOutcome = { _ in .withdrawn }
    var cameraForTask: ModelChoice?
    /// Privacy-safe, replayable evidence and policy outcome. Observation only.
    var onGateDecision: ((ConsequenceGate.Input, ConsequenceGate.Decision) -> Void)?
    /// Hides and restores what Wingsuit has drawn (the canvas and the answer note) around a
    /// pointer action and its hit test, so clicks reach the app beneath and the app beneath is what
    /// is checked. `points` are where the action lands (AppKit global points): anything drawn over
    /// them is taken off the screen for that moment, not only made click-through.
    var canvasOutOfTheWay: (_ aside: Bool, _ points: [CGPoint]) -> Void = { _, _ in }
    /// Says in the bar that something is the owner's to do ("That one's yours.").
    var handBack: (String) -> Void = { _ in }
    /// macOS does not let Wingsuit control this app yet (bundle identifier, name): ask the owner.
    var needsPermission: (_ bundleID: String, _ name: String) -> Void = { _, _ in }
    /// The owner moved the pointer while Wingsuit acted: the next pointer action waits, and the
    /// model is told.
    var ownerTookPointer: () -> Void = {}
    /// When the owner last clicked, typed or scrolled in another app (nil: not in this task), so
    /// an approval given while they were also using the Mac is not acted on blind, and typing
    /// stops when they take over. Moving the pointer alone does not count.
    var ownerActiveAt: () -> Moment? = { nil }
    /// How the last action was cut short, when it was ("Typed 12 of 40 characters, then the
    /// owner took over."), for the model's next results. Nil when it ran its course.
    private(set) var interruption: String?
    /// Makes Wingsuit's own bar give up the keyboard. True when it (or Wingsuit) had it.
    var releaseKeyboard: () -> Bool = { false }
    /// The owner's own words for the running task, so History can say where typed text came from.
    var ownerWords = "" { didSet { typedCommand = nil; clickedSearch = nil } }
    var redirected: () -> Bool = { false }
    var history: History?

    /// What the last action was about, in AppKit global points: the element clicked, scrolled or
    /// typed into, so words about it can be put beside it. Nil after opening an app, when the
    /// app's front window is what the work is about.
    private(set) var lastTarget: CGRect?

    /// A permission block ends this task with one local access card. Never
    /// send a second request asking the model to explain the same decision.
    private(set) var blockedApp: String?

    func beginTask(ownerWords: String) {
        self.ownerWords = ownerWords
        cameraForTask = nil
        lastWriteTarget = nil
        lastNavigation = nil
        blockedApp = nil
        lastTarget = nil
    }

    /// Sends the cursor toward where a call will act, as soon as the call has arrived, so it is
    /// on its way while the checks run and is never waited for. Draws only; decides nothing.
    func preview(_ call: ToolCall, seen: Sighting) {
        guard cursor != nil else { return }
        let arguments = (try? JSONDecoder().decode(ActionArguments.self, from: call.arguments)) ?? ActionArguments()
        switch call.name {
        case "click", "drag", "scroll":
            if let (_, point) = target(arguments, seen: seen) { head(to: point) }
        case "open_app":
            if let name = arguments.name, let icon = Self.dockItem(named: name.trimmingCharacters(in: .whitespaces)) { head(to: icon) }
        case "type_text":
            // Not while Wingsuit's own bar has the keyboard: the cursor would fly to the bar.
            if let focused = Self.focusedElement(), Self.app(owning: focused)?.processIdentifier != getpid(),
               let frame = Self.frame(focused) {
                head(to: Self.appKitPoint(fromAX: CGPoint(x: frame.midX, y: frame.midY)))
            }
        default:
            break
        }
    }

    /// A private source: modifier keys the owner is holding never mix into Wingsuit's events.
    private let source = CGEventSource(stateID: .privateState)

    static func location(_ x: Double?, _ y: Double?) -> String {
        guard let x, let y, abs(x) < 1_000_000, abs(y) < 1_000_000 else { return "" }
        return " · (\(Int(x)), \(Int(y)))"
    }

    static func publicShortcut(_ keys: String?) -> String? {
        let chord = (keys ?? "").lowercased()
        guard chord.wholeMatch(of: /(?:(?:cmd|command|ctrl|control|option|opt|shift|alt)\+){1,4}(?:[a-z0-9]|space|return|enter|tab|delete|up|down|left|right)|escape|tab|return|enter|delete|space|up|down|left|right/) != nil else { return nil }
        return chord
    }

    static func actionStatus(_ result: String, preview: Bool) -> String {
        if preview { return "preview" }
        if result == reviewInterrupted { return "withdrawn" }
        if result == permanentDeletionBlocked { return "skipped" }
        if result.contains("owner declined") || result.contains("owner said no") { return "declined" }
        if result.hasPrefix("Not confirmed") || result.hasPrefix("Unverified:") { return "unconfirmed" }
        if result.hasPrefix("Not run:") { return "skipped" }
        if result.hasPrefix("Not done") || result == "Stopped." { return "incomplete" }
        if result.contains("Exit status 0.") || result.hasPrefix("Verified:") { return "verified" }
        return "attempted"
    }

    /// Performs one action. Returns what happened, in a sentence the model reads.
    func perform(_ call: ToolCall, seen: Sighting, requiring expected: DriverTarget? = nil,
                 waitDeadline: Moment? = nil) async -> String {
        let arguments = (try? JSONDecoder().decode(ActionArguments.self, from: call.arguments)) ?? ActionArguments()
        interruption = nil
        lastWriteTarget = nil
        lastNavigation = nil
        // Clicking, dragging or opening a window can switch terminal tabs in the same process.
        if !["type_text", "press_keys", "wait"].contains(call.name) { typedCommand = nil }
        var result: String
        if let expected, !expected.accepts(call.name, arguments: arguments) {
            result = await gate(.init(.click, target: .unknown, evidence: .changed),
                                blocked: "Not done: the proposed action differs from the verified control.") ?? Self.stopped
        } else if !dryRun, let action = ConsequenceGate.Action(tool: call.name),
                  !seen.stillTargets(NSWorkspace.shared.frontmostApplication?.processIdentifier) {
            typedCommand = nil
            result = await gate(.init(action, target: .unknown, evidence: .changed),
                                blocked: "Not done: the front app changed. Check the new view.") ?? Self.stopped
        } else {
            switch call.name {
            case "press_keys": result = await press(arguments.keys ?? "", seen: seen,
                                                     requestedCommand: arguments.requested_command, effect: arguments.effect)
            case "open_app": result = await openApp(arguments.name ?? "")
            case "click": result = await click(arguments, seen: seen, requiring: expected)
            case "drag": result = await drag(arguments, seen: seen)
            case "type_text": result = await type(arguments.text ?? "", seen: seen)
            case "scroll": result = await scroll(arguments, seen: seen)
            case "wait": result = await wait(arguments.seconds ?? 1, seen: seen, scheduled: waitDeadline)
            default: result = "There is no tool called \(call.name)."
            }
            if call.name == "type_text", result.hasPrefix("Verified:") { clickedSearch = nil }
        }
        // Nothing an action pressed stays down, however it ended.
        let released = releaseHeld()
        if !released.isEmpty {
            lastNavigation = nil
            let line = "Released \(released.joined(separator: " and ")), which Wingsuit was still holding."
            result += " " + line
            interruption = [interruption, line].compactMap { $0 }.joined(separator: " ")
        }
        // Tool arguments, on-screen labels and replies can contain private text.
        let action = ["type_text", "press_keys", "open_app", "click", "drag", "scroll", "wait"].contains(call.name) ? call.name : "action"
        let detail: String
        switch action {
        case "type_text":
            let verb = result.hasPrefix("Verified:") ? "typed" : "requested"
            detail = " · \(verb) \((arguments.text ?? "").count) characters (\(source(of: arguments.text ?? "")))"
        case "open_app": detail = " · " + String((arguments.name ?? "").prefix(64))
        case "press_keys":
            detail = Self.publicShortcut(arguments.keys).map { " · " + $0 } ?? ""
        case "click", "drag":
            detail = Self.location(arguments.x, arguments.y) + Self.location(arguments.to_x, arguments.to_y)
        case "scroll": detail = " · scroll" + Self.location(arguments.dx ?? 0, arguments.dy ?? 0)
        case "wait": detail = " · \(arguments.seconds ?? 1)s"
        default: detail = ""
        }
        let status = Self.actionStatus(result, preview: dryRun)
        history?.record(.action, "\(action)\(detail) · \(status)")
        return result
    }

    /// The model's wait: until `seconds` after the picture it last saw was taken, so the time it
    /// spent replying (and the checks before this) counts, and only what is left is waited, on
    /// the monotonic clock. A stopped task stops waiting at once. Waits for an app or a window
    /// (`waitFor`) still end on the event itself.
    private func wait(_ seconds: Double, seen: Sighting, scheduled: Moment?) async -> String {
        let start = Moment.now
        let since = (start - seen.capturedAt).seconds
        let left = StepReport.waitLeft(asked: seconds, sincePicture: since)
        let deadline = scheduled ?? start + .seconds(left)
        while Moment.now < deadline {
            if Task.isCancelled { return Self.stopped }
            if redirected() {
                return "Interrupted by new input. Reconcile the outstanding work against the current view. Time continues from the original picture."
            }
            do { try await Task.sleep(until: min(deadline, Moment.now + .milliseconds(80)), clock: .continuous) }
            catch { return Self.stopped }
        }
        return StepReport.waitResult(waited: max(0, (deadline - start).seconds), sincePicture: since)
    }

    /// Whose words a piece of typed text is: the owner's, when their request holds it, or the
    /// model's own writing.
    private func source(of text: String) -> String {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return "nothing" }
        return ownerWords.range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            ? "the owner's words" : "written by the model"
    }

    // MARK: - Apps

    nonisolated static let pendingLaunch = "Not confirmed: Dock click posted."

    /// Opens an app the way the owner would, where they can see it: the cursor goes to its icon
    /// in the Dock and clicks it. No out-of-band launch if that fails.
    private func openApp(_ name: String) async -> String {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return "No app name was given." }
        guard let (url, exact) = Self.findApp(wanted) else { return "No app called \(wanted) was found on this Mac." }
        let appName = url.deletingPathExtension().lastPathComponent
        guard let bundleID = Bundle(url: url)?.bundleIdentifier, !bundleID.isEmpty else {
            return "Not done: the app could not be verified."
        }
        let launch = ConsequenceGate.Input(.launch, target: .navigation,
            evidence: Self.mayLaunch(bundleID) ? .verified : .restricted, ownerWords: ownerWords)
        if let blocked = await gate(launch, blocked: "Not done: \(appName) is the owner's alone; " + Self.theirs(bundleID)) {
            if blocked == Self.stopped { return blocked }
            if let icon = Self.dockItem(named: appName) { head(to: icon) }
            handBack("That one\u{2019}s yours.")
            return blocked
        }
        if Task.isCancelled || redirected() { return Self.stopped }
        if dryRun {
            if cursor != nil, let icon = Self.dockItem(named: appName) { await rehearse(at: icon) }
            return "Would open \(appName)."
        }
        lastTarget = nil
        let began = Moment.now
        let target: @MainActor () -> pid_t? = {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  Self.isSameApp(url, bundleID: app.bundleIdentifier, bundleURL: app.bundleURL) else { return nil }
            return app.processIdentifier
        }
        if let pid = target(), Self.hasWindow(pid) { return "\(appName) is already open and in front." }

        // Only the visible Dock can be clicked here. The next step sees the result.
        if let icon = Self.dockItem(named: appName, matching: url) {
            let warm = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .contains { $0.isFinishedLaunching && !$0.isTerminated }
            arrive(at: icon)
            var fullyPosted = false
            let clicked = await withPointer(endingAt: icon, valid: {
                Self.mayLaunch(bundleID) && Self.dockItem(named: appName, matching: url) == icon
            }) {
                cursor?.press()
                fullyPosted = post(.leftMouseDown, at: icon, button: .left, clicks: 1)
                    && post(.leftMouseUp, at: icon, button: .left, clicks: 1)
            }
            guard clicked, fullyPosted, !Task.isCancelled else { return clicked ? Self.stopped : notPosted }
            clickedSearch = nil
            let interrupted: @MainActor () -> Bool = { [self] in
                redirected() || (ownerActiveAt().map { $0 > began } ?? false)
            }
            let arrival = await Self.waitForLaunch(center: NSWorkspace.shared.notificationCenter,
                                                   interrupted: interrupted, target: target) { pid in
                let limit = warm ? Tuning.appWindowWait : Tuning.appColdWindowWait
                return await Self.waitFor(until: Date().addingTimeInterval(limit), windowCreatedIn: pid) {
                    interrupted() || target() != pid || Self.hasWindow(pid)
                }
            }
            guard !Task.isCancelled else { return Self.stopped }
            if interrupted() {
                let message = "Interrupted after the Dock click. Check the current view before continuing."
                interruption = message
                return message
            }
            guard let arrival, target() == arrival.pid else {
                return Self.pendingLaunch + " Check whether \(appName) is still opening. Wait for it to come forward before interacting. Do not click again."
            }
            let visible = arrival.window && Self.hasWindow(arrival.pid)
            if exact && visible { lastNavigation = (appName, arrival.pid, false) }
            history?.record(.note, String(format: "%@ came to the front in %.2f s (Dock)", appName, (Moment.now - began).seconds))
            return "Clicked \(appName) in the Dock; it is open and in front" + (visible ? "." : ", with no window showing yet.")
        }

        return "Not done: \(appName) is not in front. Use visible Finder or Spotlight controls. Verify search focus before typing and the application result before clicking."
    }

    /// What a stopped action says, for History (the model never reads it: the task has ended).
    private static let stopped = "Stopped."

    /// Whether the app at `url` is the one in front.
    static func isFront(_ url: URL) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication
        return isSameApp(url, bundleID: front?.bundleIdentifier, bundleURL: front?.bundleURL)
    }

    /// Whether a running app (its bundle identifier and where it runs from) is the app at `url`.
    /// Judged by bundle identifier, not by path: Safari and other apps that macOS updates apart
    /// from the system run from a path that differs from the one in /Applications
    /// (/Applications/Safari.app is a link to the copy that runs, and the two paths never match).
    static func isSameApp(_ url: URL, bundleID: String?, bundleURL: URL?) -> Bool {
        if let wanted = Bundle(url: url)?.bundleIdentifier, let bundleID {
            return wanted == bundleID
        }
        guard let bundleURL else { return false }
        return bundleURL.resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Launch notifications wake the check. Only a matching foreground process can
    /// start the window wait, and the same process must still have focus afterwards.
    static func waitForLaunch(center: NotificationCenter, interrupted: @escaping @MainActor () -> Bool,
                              target: @escaping @MainActor () -> pid_t?,
                              window: @MainActor (pid_t) async -> Bool) async -> (pid: pid_t, window: Bool)? {
        _ = await waitFor(until: Date().addingTimeInterval(Tuning.appFrontWait),
                          notifications: [NSWorkspace.didActivateApplicationNotification,
                                          NSWorkspace.didLaunchApplicationNotification],
                          center: center) { interrupted() || target() != nil }
        guard !Task.isCancelled, !interrupted(), let pid = target() else { return nil }
        let visible = await window(pid)
        guard !Task.isCancelled, !interrupted(), target() == pid else { return nil }
        return (pid, visible)
    }

    /// Whether a process has a window on screen that the owner would see as one of its windows:
    /// at the normal level or a little above it (panels, sheets and dialogs float there), below
    /// the menu bar, and bigger than a sliver.
    static func hasWindow(_ pid: pid_t) -> Bool {
        visibleWindow(pid) != nil
    }

    /// Bind fallback input to the same visible window. This never establishes
    /// a readable editor or proves that the text arrived.
    private static func visibleWindow(_ pid: pid_t) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let menuBar = Int(CGWindowLevelForKey(.mainMenuWindow))
        let first = windows.first { window in
            guard (window[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  let layer = window[kCGWindowLayer as String] as? Int, layer >= 0, layer < menuBar,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return false }
            let bounds = (window[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } ?? .zero
            return bounds.width >= 60 && bounds.height >= 40
        }
        return first?[kCGWindowNumber as String] as? CGWindowID
    }

    /// Waits until `ready` holds: checked at once, then whenever one of `notifications` is
    /// posted or, given a process, whenever Accessibility reports a window created in it, and
    /// every `Tuning.appWaitPoll` seconds besides (a hidden or minimised window coming back, or one
    /// made before the watching began, sends no signal). False when the deadline came first. A
    /// stopped task stops waiting at once, so Stop is never held up for the rest of the deadline.
    static func waitFor(until deadline: Date, notifications: [Notification.Name] = [], center: NotificationCenter = .default,
                                windowCreatedIn pid: pid_t? = nil, _ ready: @escaping @MainActor () -> Bool) async -> Bool {
        if ready() { return true }
        if Task.isCancelled { return false }
        let waiter = Waiter(ready: ready)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter.continuation = continuation
                for name in notifications {
                    waiter.tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                        MainActor.assumeIsolated { waiter.check() }
                    })
                }
                waiter.tokensCenter = center
                if let pid { waiter.watchWindows(of: pid) }
                waiter.deadline = Task { @MainActor in
                    let left = deadline.timeIntervalSinceNow
                    if left > 0 { try? await Task.sleep(for: .seconds(left)) }
                    waiter.finish()
                }
                waiter.poll = Task { @MainActor in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(Tuning.appWaitPoll))
                        waiter.check()
                    }
                }
                // It may have become true while the watching was set up.
                waiter.check()
                // A stop that came before the wait began found nothing to end: it ends here.
                if Task.isCancelled { waiter.finish() }
            }
        } onCancel: {
            // `finish` resumes the wait at most once, however many of these end it.
            Task { @MainActor in waiter.finish() }
        }
        return ready()
    }

    /// The middle of an app's icon in the Dock (AppKit global points), if the Dock shows one on
    /// screen. Read with Accessibility.
    static func dockItem(named name: String, matching target: URL? = nil) -> CGPoint? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let application = AXUIElementCreateApplication(dock.processIdentifier)
        for list in children(application) {
            for item in children(list) {
                guard string(item, kAXTitleAttribute)?.caseInsensitiveCompare(name) == .orderedSame,
                      let frame = frame(item) else { continue }
                if let target {
                    var raw: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(item, kAXURLAttribute as CFString, &raw) == .success,
                          let itemURL = raw as? URL, itemURL.isFileURL,
                          isSameApp(target, bundleID: Bundle(url: itemURL)?.bundleIdentifier, bundleURL: itemURL)
                    else { continue }
                }
                let center = CGPoint(x: frame.midX, y: primaryHeight - frame.midY)
                // A hidden Dock keeps its icons off the screen.
                guard NSScreen.screens.contains(where: { $0.frame.insetBy(dx: 2, dy: 2).contains(center) }) else { return nil }
                return center
            }
        }
        return nil
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    /// An element's frame in Accessibility's coordinates (top left origin).
    static func frame(_ element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        var rawPosition: CFTypeRef?, rawSize: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &rawPosition) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &rawSize) == .success,
              let rawPosition, let rawSize,
              CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID(),
              AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    static func installedApps() -> [URL] {
        let manager = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       "/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        var apps: [URL] = []
        for folder in folders {
            let items = (try? manager.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? []
            apps += items.filter { $0.pathExtension == "app" }
        }
        return apps
    }

    /// Distinguish a uniquely resolved dictation error from an exact app name.
    static func findApp(_ name: String, exactOnly: Bool = false) -> (url: URL, exact: Bool)? {
        let manager = FileManager.default
        let apps = installedApps()
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        func title(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        func shown(_ url: URL) -> String { manager.displayName(atPath: url.path).lowercased().replacingOccurrences(of: ".app", with: "") }
        guard !wanted.isEmpty, wanted.count <= 100 else { return nil }
        let names = apps.map { [title($0), shown($0)] }
        guard let match = matchApplication(wanted, names: names, exactOnly: exactOnly) else { return nil }
        return (apps[match], names[match].contains(wanted))
    }

    /// Dictation can drop a doubled letter. A tie, prefix alone or short fragment is insufficient.
    static func matchApplication(_ input: String, names: [[String]], exactOnly: Bool = false) -> Int? {
        let name = input.lowercased()
        let matches = names.indices.filter { names[$0].contains(name) }
        if !matches.isEmpty { return matches.count == 1 ? matches.first : nil }
        guard !exactOnly, name.count >= 5, name.count <= 100 else { return nil }
        let candidates = names.indices.filter { index in
            names[index].contains { abs($0.count - name.count) <= 1 && distance($0, name) == 1 }
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    /// Letters to change, add or drop to turn one name into the other.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var previous = row[0]
            row[0] = i
            for j in 1...b.count {
                let kept = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = kept
            }
        }
        return row[b.count]
    }

    // MARK: - Apps that are the owner's alone

    /// Sensitive apps are left to the user. Terminals are not among them: Wingsuit works in one
    /// with the cursor and keys like anywhere else, and Return there is asked about (`returnQuestion`).
    /// Always the owner's alone, whatever the setting: where passwords and keys live, macOS's own
    /// password and permission prompts, and Wingsuit itself.
    static let ownersAlone: Set<String> = [
        "com.apple.keychainaccess", "com.apple.Passwords",
        "com.apple.SecurityAgent", "com.apple.coreautha", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.UserNotificationCenter",
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.Dashlane", "com.dashlane.dashlanephonefinal",
    ]
    static let ownersAlonePrefixes = ["com.zlichtman.wingsuit"]
    /// Left to the owner unless they turn on "Work in protected apps": System Settings,
    /// installers and code editors, where a wrong click changes the Mac or a project.
    static let protectedApps: Set<String> = [
        "com.apple.systempreferences", "com.apple.Settings", "com.apple.installer", "com.apple.SoftwareUpdate",
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed",
    ]
    static let protectedPrefixes = ["com.jetbrains."]
    /// The owner's switch, in Settings → Permissions. Nothing the model can call changes it.
    static let protectedAppsKey = "workInProtectedApps"
    static var worksInProtectedApps: () -> Bool = { UserDefaults.standard.bool(forKey: protectedAppsKey) }
    /// Other agents' apps, whose approval dialogs are theirs to answer, never Wingsuit's.
    static let otherAgents: Set<String> = ["com.anthropic.claudefordesktop", "com.openai.chat", "com.openai.codex"]

    /// What the model is told about an app it may not work in: whether a switch of the owner's
    /// would allow it, or it is never Wingsuit's.
    static func theirs(_ bundleID: String?) -> String {
        let id = bundleID ?? ""
        let switchable = protectedApps.contains(id) || protectedPrefixes.contains { id.hasPrefix($0) }
        return switchable
            ? "Wingsuit works in it only when the owner turns on Work in protected apps in Wingsuit's Settings > Permissions. Tell the owner that, in one sentence."
            : "Wingsuit never works in it. Tell the owner it is theirs to do."
    }

    static func mayLaunch(_ bundleID: String) -> Bool {
        !isOwnersAlone(bundleID)
    }

    static func isOwnersAlone(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if ownersAlone.contains(bundleID) || ownersAlonePrefixes.contains(where: { bundleID.hasPrefix($0) }) { return true }
        guard protectedApps.contains(bundleID) || protectedPrefixes.contains(where: { bundleID.hasPrefix($0) }) else { return false }
        return !worksInProtectedApps()
    }

    /// An approval dialog of another agent: in one of their apps, a control or a front window whose
    /// words are about allowing, approving or denying something.
    private static func isAgentApproval(_ app: NSRunningApplication, label: String?) -> Bool {
        guard otherAgents.contains(app.bundleIdentifier ?? "") else { return false }
        let pattern = "\\b(allow|approve|deny|always|permission|permit|accept|confirm|run|yes)\\b"
        let window = focusedWindowTitle(of: app.processIdentifier) ?? ""
        return [label ?? "", window].contains { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func focusedWindowTitle(of pid: pid_t) -> String? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.05)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        // The type was checked just above.
        return string(window as! AXUIElement, kAXTitleAttribute)
    }

    /// There is no app to ask macOS about yet. A permission denial requires
    /// a known bundle and an actual negative response from ControlAccess.
    func unidentifiedApp(for action: ConsequenceGate.Action) async -> String {
        await gate(.init(action, target: .unknown, evidence: .changed),
                   blocked: "Not done: could not identify the target app. No input was sent. Inspect the new view and choose a visible control.")
            ?? Self.stopped
    }

    private static func appID(_ app: NSRunningApplication?) -> String? {
        guard let app, !app.isTerminated, let id = app.bundleIdentifier,
              !id.isEmpty, !id.contains(where: \.isWhitespace) else { return nil }
        return id
    }

    /// Checks the app an action lands in. An app that is the owner's alone, or another agent's
    /// approval dialog, is refused with the cursor pointing at the spot. Otherwise macOS must let
    /// Wingsuit control the app (asked before the first action in each app of a task). Nil when the
    /// action may go ahead; otherwise why not, for the model.
    private func appRefusal(_ app: NSRunningApplication?, action: ConsequenceGate.Action, label: String? = nil, pointAt point: CGPoint? = nil) async -> String? {
        guard let app, let bundleID = Self.appID(app) else {
            if dryRun { return nil }
            return await unidentifiedApp(for: action)
        }
        let name = app.localizedName ?? "that app"
        if dryRun, selfTestIgnoresAppInFront { return nil }
        if Self.isOwnersAlone(bundleID) || Self.isAgentApproval(app, label: label) {
            if let point { head(to: point) }
            handBack("That one\u{2019}s yours.")
            return await gate(.init(action, target: .unknown, evidence: .restricted),
                              blocked: "Not done: \(name) is the owner's alone. " + Self.theirs(bundleID))
        }
        // Practice posts nothing, so it needs no permission.
        if dryRun || ControlAccess.allows(bundleID) { return nil }
        blockedApp = name
        needsPermission(bundleID, name)
        return await gate(.init(action, target: .unknown, evidence: .restricted),
                          blocked: "Not done: macOS does not let Wingsuit control \(name) yet. Wingsuit has shown the access request.")
    }

    /// Require the app that owns the element under the pointer.
    private static func app(of element: Element?) -> NSRunningApplication? {
        guard let pid = element?.pid, pid > 0, pid != getpid() else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    /// The app that owns an Accessibility element (the one with the keyboard), if it can be read.
    private static func app(owning element: AXUIElement?) -> NSRunningApplication? {
        guard let element else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    /// Keys go to the window with the keyboard, which is not always the app in front: Wingsuit's
    /// own bar keeps it after the owner types a request or clicks an answer. The model's keys would
    /// then land in the composer and could start a task in the owner's name. The bar gives the
    /// keyboard back first; if Wingsuit still has it, nothing is pressed. Nil when keys may go.
    private func ownKeyboardRefusal() async -> String? {
        if dryRun && selfTestIgnoresAppInFront { return nil }
        if releaseKeyboard() || NSApp.isActive || NSApp.keyWindow != nil {
            _ = await Self.waitFor(until: Date().addingTimeInterval(0.15),
                                   notifications: [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification]) {
                !NSApp.isActive && NSApp.keyWindow == nil
            }
            if Task.isCancelled || redirected() { return Self.stopped }
        }
        guard NSApp.keyWindow != nil || NSApp.isActive else { return nil }
        return "Not done: Wingsuit's own window (its bar or Settings) has the keyboard, so keys would go into it. Click into the app first, then try again."
    }

    /// Ordinary Settings windows appear in full-display captures. The floating bar never does.
    static func frontAppLine() -> String {
        guard let front = NSWorkspace.shared.frontmostApplication else { return "unknown" }
        guard front.processIdentifier == getpid() else { return front.localizedName ?? "unknown" }
        let beneath = topWindowApp(excluding: getpid())
        return "Wingsuit (Settings may be visible, the floating bar is hidden)" + (beneath.map { "; beneath it, \($0)" } ?? "")
    }

    /// The app whose normal window is frontmost on screen, leaving out one process.
    static func topWindowApp(excluding pid: pid_t) -> String? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            guard let owner = (window[kCGWindowOwnerPID as String] as? Int).map(pid_t.init), owner != pid,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            return NSRunningApplication(processIdentifier: owner)?.localizedName
                ?? window[kCGWindowOwnerName as String] as? String
        }
        return nil
    }

    /// Checks the app keys would go to. The app in front decides macOS's permission, as for every
    /// action; the app that owns the focused element is checked as well, since that is where the
    /// keys land, so an app that is the owner's alone (Wingsuit included) is refused either way.
    private func keyboardAppRefusal(focused: AXUIElement?, pointAt: CGPoint?, action: ConsequenceGate.Action) async -> String? {
        let front = NSWorkspace.shared.frontmostApplication
        if !(dryRun && selfTestIgnoresAppInFront), let holder = Self.app(owning: focused), holder.processIdentifier != front?.processIdentifier,
           Self.isOwnersAlone(holder.bundleIdentifier) {
            if let pointAt { head(to: pointAt) }
            handBack("That one\u{2019}s yours.")
            let name = holder.localizedName ?? "that app"
            return await gate(.init(action, target: .unknown, evidence: .restricted),
                              blocked: "Not done: the keyboard is in \(name), which is the owner's alone. " + Self.theirs(holder.bundleIdentifier))
        }
        return await appRefusal(front, action: action, pointAt: pointAt)
    }

    /// Use the target process name and a fixed role vocabulary. Never write
    /// an AX label, document title, proposed text or approval question here.
    static func reviewLine(_ input: ConsequenceGate.Input, appName: String?, role: String?, observed: ConsequenceGate.Target?) -> String {
        var parts = [String]()
        if let appName, (1...48).contains(appName.utf8.count),
           appName.allSatisfy({ $0.isLetter || $0.isNumber || " .+-_&()’'".contains($0) }) {
            parts.append(appName)
        }
        if let role, let name = Element.reviewRoles[role] { parts.append(name.capitalized) }
        parts.append(input.reviewReason)
        if let observed, observed != input.target { parts.append("Model warning") }
        return parts.joined(separator: " · ")
    }

    /// All input paths use this decision before posting. An approval is scoped
    /// to this call and verified again against the original point or focus.
    func gate(_ input: ConsequenceGate.Input, question: Approval? = nil, no: String = "Not done: the owner declined.",
              blocked: String = "Not done: the owner must complete this action.",
              app: NSRunningApplication? = nil, role: String? = nil, observed: ConsequenceGate.Target? = nil,
              stillSame: (() async -> Bool)? = nil) async -> String? {
        let stopped = Task.isCancelled || redirected() || (!dryRun && !controlMode().controlsMac)
        let current = stopped ? ConsequenceGate.Input(input.action, target: input.target, evidence: .stopped) : input
        let decision = ConsequenceGate.decide(current)
        onGateDecision?(current, decision)
        guard !stopped else { return Self.stopped }
        switch decision {
        case .allow: return nil
        case .block: return current.target == .permanentDeletion ? Self.permanentDeletionBlocked : blocked
        case .ask:
            let review = question ?? Approval(question: "Continue with this action?", verb: "Continue")
            if dryRun {
                guard input.reviewsInPreview else { return nil }
                return await approved(review, no: no, stillSame: { true })
            }
            history?.record(.review, Self.reviewLine(current, appName: app?.localizedName, role: role, observed: observed))
            if let stillSame { return await approved(review, no: no, stillSame: stillSame) }
            return await approvedKey(review, no: no)
        }
    }

    /// Asks the owner, then makes sure the approval still fits what is there: the owner did not use
    /// the Mac while deciding, and `stillSame` (what the approval was about is still where it was)
    /// holds. Nil when the action may go ahead; otherwise why not, for the model.
    private func approved(_ approval: Approval, no: String, stillSame: () async -> Bool) async -> String? {
        let askedAt = Moment.now
        let mode = controlMode()
        switch await approve(approval) {
        case .withdrawn: return Self.reviewInterrupted
        case .declined: return no
        case .approved: break
        }
        guard mode == controlMode() else { return Self.stopped }
        if redirected() || Task.isCancelled || (ownerActiveAt().map { $0 > askedAt } ?? false) {
            return "Not done: the owner used the Mac while deciding. Look at the new screenshot and decide again."
        }
        guard await stillSame() else {
            return "Not done: the screen changed while the owner was deciding. Look again."
        }
        return nil
    }

    /// Asks before a key that may send or submit, then checks the keyboard is still where it was
    /// when the owner said yes: the same element in the same app, and not Wingsuit's own bar (the
    /// owner's click on the yes button can give the bar the keyboard).
    private func approvedKey(_ approval: Approval, no: String) async -> String? {
        let focusBefore = Self.focusedElement()
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var heldByWingsuit: String?
        let refusal = await approved(approval, no: no) {
            if let refusal = await ownKeyboardRefusal() {
                heldByWingsuit = refusal
                return false
            }
            let focusAfter = Self.focusedElement()
            let sameFocus = switch (focusBefore, focusAfter) {
            case (nil, nil): true
            case let (before?, after?): CFEqual(before, after)
            default: false
            }
            return sameFocus && NSWorkspace.shared.frontmostApplication?.processIdentifier == frontBefore
        }
        return heldByWingsuit ?? refusal
    }

    // MARK: - The pointer

    private func target(_ arguments: ActionArguments, seen: Sighting) -> (pixel: CGPoint, point: CGPoint)? {
        guard let x = arguments.x, let y = arguments.y else { return nil }
        let pixel = CGPoint(x: x, y: y)
        guard seen.contains(pixel) else { return nil }
        return (pixel, seen.appKitPoint(pixel))
    }

    /// Checks shared by every pointer action. Nil when it may go ahead; otherwise why not.
    private func refusal(at point: CGPoint, seen: Sighting) async -> String? {
        if let refusal = coveredRefusal(at: [point], seen: seen) { return refusal }
        if !dryRun, await screenChanged(around: point, seen: seen) {
            return "Not done: the screen around that spot changed or could not be checked. Look at the new screenshot and decide again."
        }
        return nil
    }

    /// A scroll can read an owner-only page. A click can change it. Both actions must
    /// remain in the same visible window and the same part of it until the event lands.
    struct SettingsSpot: Equatable {
        let number: Int
        let frame: CGRect
        let ownersPage: Bool
        let inContent: Bool

        func permits(scroll: Bool) -> Bool {
            scroll || !ownersPage || !inContent
        }
    }

    private func settingsSpot(at point: CGPoint) -> SettingsSpot? {
        guard let settings = settingsWindow(), settings.frame.contains(point),
              Self.isOnTop(settings.number, at: point) else { return nil }
        let inContent = point.x >= settings.frame.minX + SettingsWindow.sidebarWidth && point.y < settings.frame.maxY - 52
        return SettingsSpot(number: settings.number, frame: settings.frame, ownersPage: settings.ownersPage, inContent: inContent)
    }

    private func actInSettings(at point: CGPoint, spot: SettingsSpot, seen: Sighting, scroll: Bool, effect: String? = nil,
                               would: String, did: String, _ body: () -> Void) async -> String {
        let target = ConsequenceGate.combined(.navigation, effect: effect)
        let input = ConsequenceGate.Input(scroll ? .scroll : .click, target: target,
            evidence: spot.permits(scroll: scroll) ? .verified : .restricted, ownerWords: ownerWords)
        let blocked = input.evidence == .restricted
            ? "Not done: this page of Wingsuit's Settings is the owner's alone (Models, Voice, Chats and Permissions). You may open it for them and read it. Tell the owner which control to use."
            : "Not done: this action requires the owner's final click."
        if let refusal = await gate(input, question: AskBefore.click(nil, in: "Wingsuit’s Settings", target: target),
                                    blocked: blocked, app: .current, observed: .navigation,
                                    stillSame: { self.settingsSpot(at: point) == spot }) {
            if refusal == Self.stopped { return refusal }
            head(to: point)
            handBack("That one\u{2019}s yours.")
            return refusal
        }
        guard !redirected(), !Task.isCancelled else { return Self.stopped }
        if dryRun {
            await rehearse(at: point)
            return would
        }
        if let refusal = await refusal(at: point, seen: seen) { return refusal }
        lastTarget = CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        arrive(at: point)
        let posted = await withPointer(endingAt: point, aside: false, valid: {
            self.settingsSpot(at: point) == spot && !(self.ownerActiveAt().map { $0 > seen.capturedAt } ?? false)
        }, body)
        return posted ? did : notPosted
    }

    private func click(_ arguments: ActionArguments, seen: Sighting, requiring expected: DriverTarget?) async -> String {
        guard let (_, point) = target(arguments, seen: seen) else { return "Not done: that point is outside the screenshot." }
        let changed = "Not done: the verified control changed. Inspect the new view."
        if let settings = settingsSpot(at: point) {
            guard expected == nil else { return changed }
            return await actInSettings(at: point, spot: settings, seen: seen, scroll: false, effect: arguments.effect,
                                       would: "Would click in Wingsuit's Settings.",
                                       did: "Clicked in Wingsuit's Settings. Check the next picture.") {
                cursor?.press()
                post(.leftMouseDown, at: point, button: .left, clicks: 1)
                post(.leftMouseUp, at: point, button: .left, clicks: 1)
            }
        }
        if let refusal = await refusal(at: point, seen: seen) { return refusal }
        let first = dryRun && selfTestIgnoresAppInFront ? nil : elementBeneathDrawings(at: point)
        let initial = pointerOwner(first, at: point, seen: seen)
        let retried = !dryRun && Self.appID(initial.app) == nil
        let element: Element?
        let app: NSRunningApplication?
        if retried {
            // AX and the window server can briefly disagree during a transition.
            // Retry the observation once, never the click and never a permission denial.
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, !redirected(), controlMode().controlsMac,
                  !(ownerActiveAt().map { $0 > seen.capturedAt } ?? false) else { return Self.stopped }
            if let refusal = await refusal(at: point, seen: seen) { return refusal }
            guard !Task.isCancelled, !redirected(), controlMode().controlsMac,
                  !(ownerActiveAt().map { $0 > seen.capturedAt } ?? false) else { return Self.stopped }
            let fresh = elementBeneathDrawings(at: point)
            guard settingsSpot(at: point) == nil,
                  Self.retryMatches(first, originalPID: initial.pid, fresh: fresh, at: point, seen: seen,
                                    front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                    window: Self.appBeneath(at: Self.cgPoint(point))) else {
                return await unidentifiedApp(for: .click)
            }
            element = fresh
            app = Self.app(of: fresh)
        } else {
            element = first
            app = initial.app
        }
        if let expected, !expected.matches(element, in: seen) { return changed }
        let label = element.map { $0.description } ?? "that spot"
        if let refusal = await appRefusal(app, action: .click, label: element?.label, pointAt: point) { return refusal }
        let bundleID = Self.appID(app)
        let name = app?.localizedName ?? "this app"
        let right = arguments.button == "right"
        let reviewable = !right && !dryRun && bundleID != nil && app?.isActive == true &&
            seen.stillTargets(app?.processIdentifier) && Self.appBeneath(at: Self.cgPoint(point)) == app?.processIdentifier
        let input = ConsequenceGate.click(element, ownerWords: ownerWords, effect: arguments.effect,
                                          canReviewPoint: reviewable)
        if input.evidence == .missing || input.evidence == .reviewablePoint, !dryRun { arrive(at: point) }
        let question = AskBefore.click(element, in: name, target: input.target, right: right)
        if let refusal = await gate(input, question: question, no: "Not done: the owner declined the click.",
                                    blocked: ConsequenceGate.playbackConflict(input, effect: arguments.effect)
                                        ?? "Not done: this control is disabled, protected or requires the owner’s final click.",
                                    app: app, role: element?.role, observed: element?.gateTarget ?? .unknown,
                                    stillSame: {
            guard self.sameHit(element, current: self.elementBeneathDrawings(at: point), pid: app?.processIdentifier, at: point)
            else { return false }
            return await !self.screenChanged(around: point, seen: seen)
        }) {
            if input.target == .purchase || input.target == .permanentDeletion { head(to: point) }
            return refusal
        }
        guard !redirected(), !Task.isCancelled else { return Self.stopped }
        let count = ConsequenceGate.decide(input) == .allow && input.target != .playback
            && arguments.effect != "play" && arguments.effect != "pause"
            ? min(max(arguments.clicks ?? 1, 1), 2) : 1
        if dryRun {
            await rehearse(at: point)
            return "Would \(right ? "right-click" : count == 2 ? "double-click" : "click") \(label)."
        }
        let search = right ? nil : Self.searchTarget(of: element)
        lastTarget = element?.frame ?? CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        // The cursor is already on its way (`preview`); it finishes the trip as the click lands.
        arrive(at: point)
        var fullyPosted = false
        var navigation: (String, pid_t, Bool)?
        let posted = await withPointer(endingAt: point, valid: {
            let hit = Self.element(at: point)
            guard self.sameHit(element, current: hit, pid: app?.processIdentifier, at: point),
                  !(self.ownerActiveAt().map { $0 > seen.capturedAt } ?? false)
            else { return false }
            if retried {
                guard let app, let bundleID, Self.appID(app) == bundleID, hit?.frame == element?.frame,
                      seen.stillTargets(NSWorkspace.shared.frontmostApplication?.processIdentifier),
                      Self.appBeneath(at: Self.cgPoint(point)) == app.processIdentifier,
                      !Self.isOwnersAlone(bundleID), !Self.isAgentApproval(app, label: hit?.label),
                      ControlAccess.allows(bundleID) else { return false }
            }
            guard let element, let current = hit else { return expected == nil && seen.stillTargets(app?.processIdentifier) }
            if !right, search != Self.searchTarget(of: current) { return false }
            if let expected {
                guard expected.matches(current, in: seen),
                      expected.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      !(self.ownerActiveAt().map { $0 > seen.capturedAt } ?? false) else { return false }
            }
            if !right, count == 1, input.target.opensView, seen.stillTargets(current.pid),
               current.identity == element.identity, current.navigationRole != nil, element.enabled == true {
                navigation = (current.label, current.pid, current.structure == .webLink && element.structure == .webLink)
            }
            return true
        }) {
            cursor?.press()
            for n in 1...count {
                guard post(right ? .rightMouseDown : .leftMouseDown, at: point, button: right ? .right : .left, clicks: Int64(n)),
                      post(right ? .rightMouseUp : .leftMouseUp, at: point, button: right ? .right : .left, clicks: Int64(n))
                else { return }
            }
            fullyPosted = true
            clickedSearch = search
        }
        guard posted, fullyPosted else { return posted ? Self.stopped : notPosted }
        if let navigation, navigation.1 == NSWorkspace.shared.frontmostApplication?.processIdentifier {
            lastNavigation = navigation
        }
        return "\(right ? "Right-clicked" : count == 2 ? "Double-clicked" : "Clicked") \(label)."
    }

    private func drag(_ arguments: ActionArguments, seen: Sighting) async -> String {
        guard let (_, start) = target(arguments, seen: seen),
              let toX = arguments.to_x, let toY = arguments.to_y, seen.contains(CGPoint(x: toX, y: toY))
        else { return "Not done: a point is outside the screenshot." }
        let end = seen.appKitPoint(CGPoint(x: toX, y: toY))
        if let refusal = await refusal(at: start, seen: seen) { return refusal }
        if let refusal = await refusal(at: end, seen: seen) { return refusal }
        let ignore = dryRun && selfTestIgnoresAppInFront
        let destination = ignore ? nil : elementBeneathDrawings(at: end)
        let to = pointerApp(destination, at: end, seen: seen)
        if let refusal = await appRefusal(to, action: .drag, label: destination?.label, pointAt: end) { return refusal }
        let element = ignore ? nil : elementBeneathDrawings(at: start)
        let from = pointerApp(element, at: start, seen: seen)
        if let refusal = await appRefusal(from, action: .drag, label: element?.label, pointAt: start) { return refusal }
        let input = ConsequenceGate.drag(from: element, to: destination, ownerWords: ownerWords)
        let review = Approval(question: "Drag \(element?.description ?? "this item") to \(destination?.description ?? "the indicated spot")?",
                              verb: "Drag once", kind: input.target == .delete ? .deleting : input.target == .send ? .sending : .other)
        let atDestination = input.target == destination?.gateTarget
        if let refusal = await gate(input, question: review, app: atDestination ? to : from,
                                    role: atDestination ? destination?.role : element?.role, stillSame: {
            guard self.sameHit(element, current: self.elementBeneathDrawings(at: start), pid: from?.processIdentifier, at: start),
                  self.sameHit(destination, current: self.elementBeneathDrawings(at: end), pid: to?.processIdentifier, at: end),
                  await !self.screenChanged(around: start, seen: seen) else { return false }
            return await !self.screenChanged(around: end, seen: seen)
        }) { return refusal }
        if dryRun {
            if cursor != nil {
                await rehearseArrival(at: start)
                await cursor?.drag(to: end)
            }
            return "Would drag from one point to another."
        }
        lastTarget = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x) + 2, height: abs(end.y - start.y) + 2)
        arrive(at: start)
        async let animation: Void = cursor?.drag(to: end) ?? ()
        let posted = await withPointer(endingAt: end, from: start, valid: {
            self.sameHit(element, current: Self.element(at: start), pid: from?.processIdentifier, at: start)
                && self.sameHit(destination, current: Self.element(at: end), pid: to?.processIdentifier, at: end)
                && !(self.ownerActiveAt().map { $0 > seen.capturedAt } ?? false)
        }) {
            post(.leftMouseDown, at: start, button: .left, clicks: 1)
            for step in 1...12 {
                let t = CGFloat(step) / 12
                post(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), button: .left, clicks: 1)
                usleep(12_000)
            }
            post(.leftMouseUp, at: end, button: .left, clicks: 1)
        }
        await animation
        if posted { clickedSearch = nil }
        return posted ? "Dragged." : notPosted
    }

    private func scroll(_ arguments: ActionArguments, seen: Sighting) async -> String {
        guard let (_, point) = target(arguments, seen: seen) else { return "Not done: that point is outside the screenshot." }
        if let settings = settingsSpot(at: point) {
            let lines = max(-10_000, min(10_000, ((arguments.dy ?? 0) / seen.scale).rounded()))
            // Reading any page is fine: scrolling changes nothing.
            return await actInSettings(at: point, spot: settings, seen: seen, scroll: true,
                                       would: "Would scroll Wingsuit's Settings.", did: "Scrolled.") {
                post(.mouseMoved, at: point, button: .left, clicks: 0)
                if let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: -Int32(lines), wheel2: 0, wheel3: 0) {
                    event.location = Self.cgPoint(point)
                    event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
                    Self.markPosted()
                    event.post(tap: .cghidEventTap)
                }
            }
        }
        if let refusal = await refusal(at: point, seen: seen) { return refusal }
        // Validate model-provided numbers before conversion and negation.
        let y = ((arguments.dy ?? 0) / seen.scale).rounded()
        let x = ((arguments.dx ?? 0) / seen.scale).rounded()
        guard abs(x) <= 10_000, abs(y) <= 10_000 else { return "Not done: scroll distance is out of range." }
        let dy = Int32(y), dx = Int32(x)
        let element = dryRun && selfTestIgnoresAppInFront ? nil : elementBeneathDrawings(at: point)
        let app = pointerApp(element, at: point, seen: seen)
        if let refusal = await appRefusal(app, action: .scroll, label: element?.label, pointAt: point) { return refusal }
        if let refusal = await gate(.init(.scroll, target: .navigation, ownerWords: ownerWords)) { return refusal }
        if dryRun {
            if cursor != nil { await rehearseArrival(at: point) }
            if dx != 0, dy == 0 {
                return "Would scroll \(abs(dx)) points \(dx < 0 ? "left" : "right")."
            }
            return "Would scroll \(dy) points."
        }
        lastTarget = element?.frame ?? CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        arrive(at: point)
        let posted = await withPointer(endingAt: point, valid: {
            self.sameHit(element, current: Self.element(at: point), pid: app?.processIdentifier, at: point)
                && !(self.ownerActiveAt().map { $0 > seen.capturedAt } ?? false)
        }) {
            post(.mouseMoved, at: point, button: .left, clicks: 0)
            // Positive dy scrolls down, which is a negative wheel value.
            if !Task.isCancelled,
               let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: -dy, wheel2: -dx, wheel3: 0) {
                event.location = Self.cgPoint(point)
                event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
                Self.markPosted()
                event.post(tap: .cghidEventTap)
            }
        }
        return posted ? "Scrolled." : notPosted
    }

    /// Sends the cursor drawing toward a spot without waiting for it. When it is hidden it sets
    /// off from the bar, so the owner sees where it goes.
    private func head(to point: CGPoint) {
        guard let cursor else { return }
        if !cursor.model.visible {
            let bar = ownWindows().first
            cursor.appear(at: bar.map { CGPoint(x: $0.midX, y: $0.minY + 20) } ?? point)
        }
        cursor.glide(to: point)
    }

    /// Makes sure the cursor is at the spot by the time the event lands: whatever is left of its
    /// glide is covered within 40 ms. Never waits.
    private func arrive(at point: CGPoint) {
        head(to: point)
        cursor?.snap(to: point)
    }

    /// Practice: the cursor goes all the way to the spot, so the owner can watch.
    private func rehearseArrival(at point: CGPoint) async {
        head(to: point)
        await cursor?.arrival()
    }

    /// Practice: the cursor goes to the spot and shows the click, and nothing is posted.
    private func rehearse(at point: CGPoint) async {
        guard cursor != nil else { return }
        await rehearseArrival(at: point)
        await cursor?.click()
    }

    /// A missing AX label need not stop an owner-reviewed click. The app,
    /// permission and matching pixels are still required, including after review.
    private func pointerApp(_ hit: Element?, at point: CGPoint, seen: Sighting) -> NSRunningApplication? {
        pointerOwner(hit, at: point, seen: seen).app
    }

    private func pointerOwner(_ hit: Element?, at point: CGPoint, seen: Sighting) -> (app: NSRunningApplication?, pid: pid_t?) {
        if let hit { return (Self.app(of: hit), hit.pid) }
        guard !dryRun, let pid = Self.appBeneath(at: Self.cgPoint(point)) else { return (nil, nil) }
        return (seen.stillTargets(pid) ? NSRunningApplication(processIdentifier: pid) : nil, pid)
    }

    /// Require fresh AX evidence from the same visible process as the picture.
    /// A helper with no bundle ID cannot be silently reassigned to the front app.
    static func retryMatches(_ first: Element?, originalPID: pid_t?, fresh: Element?, at point: CGPoint,
                             seen: Sighting, front: pid_t?, window: pid_t?) -> Bool {
        guard let fresh, fresh.identity != nil, seen.stillTargets(fresh.pid),
              let frame = fresh.frame, frame.width > 1, frame.height > 1, frame.contains(point),
              front == fresh.pid, window == fresh.pid, fresh.pid != getpid(),
              originalPID == nil || (originalPID == 0 && first?.pid == 0) || originalPID == fresh.pid else { return false }
        guard let first else { return true }
        return (first.pid == 0 || first.pid == fresh.pid) && first.frame == fresh.frame && sameControl(first, fresh)
    }

    private func sameHit(_ expected: Element?, current: Element?, pid: pid_t?, at point: CGPoint) -> Bool {
        guard let pid, pid > 0 else { return false }
        if expected == nil && current == nil { return Self.appBeneath(at: Self.cgPoint(point)) == pid }
        guard let expected, let current else { return false }
        return current.pid == pid && current.pid == expected.pid && Self.sameControl(expected, current)
    }

    private static func sameControl(_ expected: Element, _ current: Element) -> Bool {
        current.role == expected.role
            && current.identity == expected.identity && current.enabled == expected.enabled
            && current.protectedInput == expected.protectedInput && current.label == expected.label
            && current.structure == expected.structure && current.gateTarget == expected.gateTarget
    }

    /// Why the last `withPointer` posted nothing, for the model.
    private var notPosted = Executor.stopped

    /// Lets the action reach the app beneath anything Wingsuit has drawn, then puts the owner's
    /// pointer back where it was, but only if it is still where Wingsuit's last event left it
    /// (`end`). If it has moved, the owner has taken it: it stays where they put it, and the task
    /// pauses as for any other input of theirs.
    private func withPointer(endingAt end: CGPoint, from start: CGPoint? = nil, aside: Bool = true,
                             valid: () -> Bool, _ body: () -> Void) async -> Bool {
        let lastInput = ownerActiveAt()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownerPointer = NSEvent.mouseLocation
        Self.holdsPointer = true
        defer { Self.holdsPointer = false }
        if aside { outOfTheWay(true, [start, end].compactMap { $0 }) }
        defer { if aside { outOfTheWay(false, []) } }
        // Let the window server take the click-through change before the events.
        if !clickThrough.isEmpty { try? await Task.sleep(for: .milliseconds(15)) }
        if start == nil { await cursor?.arrival() }
        let why: String? = Task.isCancelled || !controlMode().controlsMac ? Self.stopped
            : redirected() ? "Interrupted by new input. No input was posted. Reconcile with the current view."
            : front != NSWorkspace.shared.frontmostApplication?.processIdentifier
            ? "Not done: the front app changed just before the action. No input was posted. Look at the new screenshot."
            : lastInput != ownerActiveAt()
            ? "Not done: the owner used the Mac just before the action. No input was posted. Look at the new screenshot and decide again."
            : !valid() ? "Not done: the target under that spot changed, or the owner used the Mac, after your screenshot. No input was posted. Inspect the new view."
            : nil
        if let why { notPosted = why; return false }
        body()
        // The app clicked keeps the keyboard: the bar does not take it back.
        keyAfterAside = false
        // Let the events land before the owner's pointer goes back.
        try? await Task.sleep(for: .milliseconds(90))
        let now = NSEvent.mouseLocation
        if abs(now.x - end.x) <= 1, abs(now.y - end.y) <= 1 {
            CGWarpMouseCursorPosition(Self.cgPoint(ownerPointer))
            CGAssociateMouseAndMouseCursorPosition(1)
        } else {
            ownerTookPointer()
        }
        return true
    }

    /// The control under a point of the app beneath, with Wingsuit's own drawings out of the way
    /// for the moment of the hit test: otherwise a note's X there would be found, and the action
    /// refused as being in Wingsuit, which is the owner's alone.
    private func elementBeneathDrawings(at point: CGPoint) -> Element? {
        outOfTheWay(true, [point])
        defer { outOfTheWay(false, []) }
        return Self.element(at: point)
    }

    // MARK: - Wingsuit's own windows, out of the way

    /// Wingsuit's bar and wings, taken off the screen for the moment of an action under them, to
    /// be put back after it, front to back, each with whether it had the keyboard.
    private var setAside: [(window: NSWindow, wasKey: Bool)] = []
    /// Wingsuit's floating windows letting the pointer through for the moment of an action.
    private var clickThrough: [NSWindow] = []
    /// Whether the window that had the keyboard gets it back when they return: yes after a look
    /// at what is under a point, no once an action has gone to the app beneath.
    private var keyAfterAside = true

    /// Everything of Wingsuit's that is over `points` steps aside for the moment (`aside`), or
    /// comes back: what it has drawn (`canvasOutOfTheWay`), and its own windows. The model never
    /// sees those windows (its pictures leave Wingsuit out), so a spot it chose under the bar is
    /// in the app beneath, and the action goes there instead of being refused. Practice posts
    /// nothing, so nothing of the owner's moves then.
    private func outOfTheWay(_ aside: Bool, _ points: [CGPoint]) {
        canvasOutOfTheWay(aside, points)
        guard !dryRun else { return }
        if aside {
            keyAfterAside = true
            // Most actions land nowhere near Wingsuit's windows: nothing more to ask then.
            let windows = ownWindows(at: points)
            guard !windows.isEmpty else { return }
            // Front to back, as the window server has them (AppKit's own list leaves panels out).
            let order = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? [])
                .compactMap { $0[kCGWindowNumber as String] as? Int }
            for window in windows.sorted(by: {
                (order.firstIndex(of: $0.windowNumber) ?? 0) < (order.firstIndex(of: $1.windowNumber) ?? 0)
            }) {
                if window.level > .normal {
                    // The bar and the wings float above every app: for the moment of the action
                    // they let the pointer through to the app beneath, and stay on screen.
                    if !window.ignoresMouseEvents {
                        clickThrough.append(window)
                        window.ignoresMouseEvents = true
                    }
                } else {
                    // A normal window (Settings) goes behind the others, as when the owner clicks
                    // another app's window, and stays there.
                    window.orderBack(nil)
                }
            }
        } else {
            // Back to front, so they keep their order. The one that had the keyboard gets it
            // back after a look, never after an action: the app clicked keeps it then.
            for (window, wasKey) in setAside.reversed() {
                if wasKey && keyAfterAside { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
            }
            setAside = []
            for window in clickThrough { window.ignoresMouseEvents = false }
            clickThrough = []
        }
    }

    /// Wingsuit's own windows (the bar, the wings, Settings) on top at any of `points` (AppKit
    /// global points). A normal window counts only where no other app's window covers it.
    private func ownWindows(at points: [CGPoint]) -> [NSWindow] {
        guard !points.isEmpty else { return [] }
        return NSApp.windows.filter { window in
            window.isVisible
                && points.contains { point in
                    window.frame.insetBy(dx: -4, dy: -4).contains(point)
                        && (window.level > .normal || Self.isOnTop(window.windowNumber, at: point))
                }
        }
    }

    /// Whether a normal-level window is the top one of its level at a point: the window list runs
    /// front to back.
    private static func isOnTop(_ number: Int, at point: CGPoint) -> Bool {
        let spot = cgPoint(point)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            let bounds = (window[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } ?? .zero
            guard bounds.contains(spot), (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            return window[kCGWindowNumber as String] as? Int == number
        }
        return false
    }

    /// When one of Wingsuit's own windows is over a spot and cannot step aside, why the action is
    /// not done, with where the window is in the model's picture so it can take another route.
    /// Nil when nothing of Wingsuit's is in the way, or what is there steps aside.
    private func coveredRefusal(at points: [CGPoint], seen: Sighting) -> String? {
        guard !dryRun else { return nil }
        // A window of Wingsuit's that can be found steps aside (`outOfTheWay`); a normal one that
        // another app's window covers there is not in the way at all.
        guard let frame = ownWindows().first(where: { frame in
            points.contains { frame.insetBy(dx: -4, dy: -4).contains($0) }
                && !NSApp.windows.contains { $0.isVisible && $0.frame == frame }
        }) else { return nil }
        let corner = seen.pixel(CGPoint(x: frame.minX, y: frame.maxY)) ?? .zero
        let size = CGSize(width: frame.width * seen.scale, height: frame.height * seen.scale)
        return "Not done: that spot is under Wingsuit's own bar, at \(Int(corner.x)),\(Int(corner.y)) "
            + "(\(Int(size.width)) by \(Int(size.height)) pixels), which your pictures leave out. Reach it another way, "
            + "such as a keyboard shortcut."
    }

    @discardableResult
    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clicks: Int64) -> Bool {
        // A stopped task never posts anything, whatever stage it was at when it was stopped.
        guard !Task.isCancelled else { return false }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: Self.cgPoint(point), mouseButton: button) else { return false }
        event.setIntegerValueField(.mouseEventClickState, value: clicks)
        event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        Self.markPosted()
        event.post(tap: .cghidEventTap)
        let name = button == .right ? "the right mouse button" : button == .left ? "the left mouse button" : "a mouse button"
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let up: CGEventType = type == .leftMouseDown ? .leftMouseUp : type == .rightMouseDown ? .rightMouseUp : .otherMouseUp
            held[name] = { [source] in
                guard let event = CGEvent(mouseEventSource: source, mouseType: up,
                                          mouseCursorPosition: Self.cgPoint(NSEvent.mouseLocation), mouseButton: button) else { return }
                event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
                Self.markPosted()
                event.post(tap: .cghidEventTap)
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            held[name] = nil
        default:
            break
        }
        return true
    }

    // MARK: - Nothing left held

    /// Keys and mouse buttons Wingsuit has pressed and not yet let go, by name, each with the
    /// event that lets it go. Every press is followed by its release in the same moment, and
    /// modifiers only ever go as flags on Wingsuit's own key events (never as a key held down),
    /// so this is empty after every action that ran its course; it makes sure an action cut
    /// short at any point (a stopped task posts nothing more) still leaves nothing down.
    private var held: [String: () -> Void] = [:]

    /// Lets go of anything still held, even in a stopped task, and says what it was.
    private func releaseHeld() -> [String] {
        let names = held.keys.sorted()
        for name in names { held[name]?() }
        held = [:]
        if !names.isEmpty { history?.record(.note, "released \(names.joined(separator: " and ")), still held after an action") }
        return names
    }

    /// Notes that Wingsuit has just posted an event, for the short window in which what the
    /// owner-watch sees is taken to be Wingsuit's.
    private static func markPosted() {
        ownEventsUntil = Date().addingTimeInterval(ownEventWindow)
        // The first event of a step; the task runner clears it before each step.
        if lastPostedAt == nil { lastPostedAt = .now }
    }

    /// AppKit global points (bottom left origin) to the top-left-origin coordinates events use.
    static func cgPoint(_ point: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    // MARK: - The keyboard

    private func type(_ text: String, seen: Sighting) async -> String {
        guard !text.isEmpty else { return "Nothing to type." }
        if let kind = Secrets.kind(in: text) {
            return await gate(.init(.type, target: .field, evidence: .protectedInput),
                blocked: "Not done: the text looks like \(kind). Only the owner may enter it.") ?? Self.stopped
        }
        guard let typed = Self.typedLines(text) else {
            return "Not done: the text holds a control character. Type plain text only, and use press_keys for keys."
        }
        // Before anything reads the focus: while the bar has the keyboard, the focus is
        // Wingsuit's own text field and the keys would go into it.
        if let refusal = await ownKeyboardRefusal() { return refusal }
        if !dryRun, !seen.stillTargets(NSWorkspace.shared.frontmostApplication?.processIdentifier) {
            return "Not done: keyboard focus changed. Check the new view."
        }
        if !(dryRun && selfTestIgnoresAppInFront), IsSecureEventInputEnabled() || Self.focusedIsSecure() {
            return await gate(.init(.type, target: .field, evidence: .protectedInput),
                blocked: "Not done: a password field has the keyboard. The owner types passwords themselves.") ?? Self.stopped
        }
        let focused = dryRun && selfTestIgnoresAppInFront ? nil : Self.focusedElement()
        if let search = clickedSearch, !dryRun {
            guard let focused, search.field == ControlIdentity(focused),
                  seen.stillTargets(search.pid) else { return Self.searchMoved }
        }
        lastWriteTarget = focused
        if let focused, let kind = Secrets.field(Self.fieldWords(focused)) {
            if let frame = Self.frame(focused) { head(to: Self.appKitPoint(fromAX: CGPoint(x: frame.midX, y: frame.midY))) }
            handBack("That one\u{2019}s yours.")
            return await gate(.init(.type, target: .field, evidence: .protectedInput),
                blocked: "Not done: the field with the keyboard is for \(kind). The owner types that themselves.") ?? Self.stopped
        }
        let pointAt = focused.flatMap(Self.frame).map { Self.appKitPoint(fromAX: CGPoint(x: $0.midX, y: $0.midY)) }
        if let refusal = await keyboardAppRefusal(focused: focused, pointAt: pointAt, action: .type) { return refusal }
        if !(dryRun && selfTestIgnoresAppInFront), let front = NSWorkspace.shared.frontmostApplication,
           Self.terminals.contains(front.bundleIdentifier ?? "") {
            guard clickedSearch == nil else { return Self.searchMoved }
            return await typeCommand(typed, in: front, pointAt: pointAt, seen: seen)
        }
        typedCommand = nil
        // What has the keyboard: a field Wingsuit can write and check exactly (`FocusedWriter`),
        // or else what the focus and the elements around it say (`focusFacts`).
        let writer: FocusedWriter?
        switch focused.map(FocusedWriter.resolve) ?? .unknown {
        case .blocked:
            return await gate(.init(.type, target: .field, evidence: .disabled),
                blocked: "Not done: the editor is protected, read-only, disabled or outside the active window. Check the target.") ?? Self.stopped
        case let .writer(field): writer = field
        case .unknown: writer = nil
        }
        if let search = clickedSearch, !dryRun, writer?.matchesSearch(search) != true {
            lastWriteTarget = nil
            return Self.searchMoved
        }
        let facts = writer == nil ? Self.focusFacts(focused) : nil
        let plan = Self.lineBreaks(typed, severalLines: writer.map { $0.kind != .singleLine } ?? facts?.takesSeveralLines ?? false,
                                   bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        // Only line breaks, where they end an entry: just Return, asked about as with press_keys.
        if plan.lines == [""] { return await press("return", seen: seen) }
        let count = Self.typedLength(plan.lines)
        let input = ConsequenceGate.typing(facts, ownerWords: ownerWords)
        if let refusal = await gate(input, blocked: input.evidence == .restricted
            ? "Not run: a non-editable control has focus. Focus the intended field and check the next view."
            : "Not done: the editor is protected, read-only or disabled.") { return refusal }
        if dryRun {
            if let pointAt, cursor != nil {
                await rehearseArrival(at: pointAt)
                cursor?.setTyping(true)
                try? await Task.sleep(for: .milliseconds(300))
                cursor?.setTyping(false)
            }
            return "Would type \(count) characters" + (plan.enter ? " and then press Return." : ".")
        }
        // If AX exposes only a container, keep the window identity for the
        // whole write. Never send a tab or embedded Return into a blind target.
        let opaque = input.evidence == .missing
        if opaque && (plan.lines.count != 1 || plan.lines.first?.contains("\t") == true) {
            return "Not run: focus a writable editor before entering tabs or multiple lines."
        }
        let window = opaque ? NSWorkspace.shared.frontmostApplication.flatMap { Self.visibleWindow($0.processIdentifier) } : nil
        guard !opaque || window != nil, !IsSecureEventInputEnabled(), !Self.focusedIsSecure(),
              seen.stillTargets(NSWorkspace.shared.frontmostApplication?.processIdentifier),
              focused.map(ControlIdentity.init) == Self.focusedElement().map(ControlIdentity.init)
        else { return "Not run: keyboard focus changed. Check the new view." }
        let written: String
        if let writer {
            written = await write(plan.lines, with: writer, soft: plan.soft, pointAt: pointAt, seen: seen)
        } else {
            written = await typeByKeys(plan.lines, focused: focused, facts: facts ?? FocusFacts(), soft: plan.soft,
                                       pointAt: pointAt, seen: seen, window: window)
        }
        // When typing is refused, what the focus said goes in History, so the next refusal shows
        // exactly what the app reports: roles and text attributes, never any text, and nothing
        // at all around a secret.
        if written.hasPrefix("Not done:"), let focused {
            let said = facts ?? Self.focusFacts(focused)
            if !said.secret { history?.record(.note, "typing refused; the focus said: \(said.diagnostic)") }
        }
        guard plan.enter else { return written }
        guard written.hasPrefix("Verified:"), let focused, let current = Self.focusedElement(), CFEqual(focused, current),
              seen.stillTargets(NSWorkspace.shared.frontmostApplication?.processIdentifier),
              !(ownerActiveAt().map { $0 > seen.capturedAt } ?? false) else {
            return written + " Return was not pressed. Verify the field and its contents in the new view."
        }
        let outcome = await press("return", seen: seen, expectedField: focused)
        return written + (outcome.hasPrefix("Pressed ") ? " Then pressed Return." : " Return was not pressed. " + outcome)
    }

    /// Read only after the protected keyboard check.
    private func terminalPrompt() -> TerminalPrompt? {
        guard let front = NSWorkspace.shared.frontmostApplication, Self.terminals.contains(front.bundleIdentifier ?? ""),
              let focus = Self.focusedElement(), Self.app(owning: focus)?.processIdentifier == front.processIdentifier else { return nil }
        guard !FocusedWriter.protected(focus) else { return nil }
        // Many terminals and prompts give no readable row. The row is evidence when there is
        // one, never a condition for using the terminal.
        let row = TerminalPrompt.activeRow(Self.readableText(focus), caret: FocusedWriter.selection(of: focus))
        return TerminalPrompt(pid: front.processIdentifier, focus: focus, ownerChange: ownerActiveAt(), row: row)
    }

    /// Type a single line. Running it requires a new observation of the prompt.
    private func typeCommand(_ typed: [String], in app: NSRunningApplication,
                             pointAt: CGPoint?, seen: Sighting) async -> String {
        let plan = Self.trailingReturn(typed)
        guard plan.lines.count == 1, let line = plan.lines.first, !line.contains("\t") else {
            return "Not done: terminal input must be one line without tabs."
        }
        let name = app.localizedName ?? "the terminal"
        if dryRun {
            _ = await gate(.init(.type, target: .terminal, ownerWords: ownerWords))
            return "Would type \(line.count) characters in \(name)."
        }
        let pending = typedCommand
        guard !line.isEmpty else { return "Not done: terminal Return requires press_keys after checking the prompt." }
        guard pending == nil else {
            return "Not done: a line Wingsuit typed is already at the prompt. Read it in the picture, then press Return or clear it."
        }
        guard !protectedKeyboardTarget(), let before = terminalPrompt(), before.pid == app.processIdentifier else {
            return "Not done: terminal focus could not be confirmed. Click in the terminal and check the picture."
        }
        if let refusal = await gate(.init(.type, target: .terminal, evidence: before.row == nil ? .missing : .verified,
                                          ownerWords: ownerWords)) { return refusal }
        let result = await typeByKeys([line], focused: before.focus, facts: FocusFacts(), soft: false, pointAt: pointAt, seen: seen, window: nil)
        guard !Task.isCancelled, !redirected(), interruption == nil, !protectedKeyboardTarget(),
              let after = terminalPrompt(), before.sameKeyboard(as: after) else {
            return "Not done: terminal typing was interrupted. Inspect the prompt for partial text before continuing."
        }
        // A custom prompt can accept input. Only a confirmed insertion at an empty
        // prompt can qualify for the exact-command exception to Return review.
        let verified = result.hasPrefix("Verified:") && after.showsInsertion(line, after: before)
        typedCommand = (after, line, verified)
        let typed = verified ? "Terminal: typed \(line.count) characters in \(name)."
            : "Terminal: attempted \(line.count) characters in \(name). The entire line is unverified."
        return typed + " Return was not pressed. Read the whole line in the new picture before press_keys return. Do not retype it."
    }

    /// How typed text goes in: its lines, whether a Return follows them, and whether the line
    /// breaks between them are new lines with no question (`softLineBreaks`). In an editor that
    /// takes several lines every line break is text, the last one too: writing an email body
    /// never presses a Return that could send. Elsewhere a line break at the end is the Return
    /// that ends an entry (a search, an address): written and checked first, then pressed once,
    /// asked about where it may send or submit (`trailingReturn`).
    static func lineBreaks(_ typed: [String], severalLines: Bool, bundleID: String?) -> (lines: [String], enter: Bool, soft: Bool) {
        if softLineBreaks(multiline: severalLines, bundleID: bundleID) { return (typed, false, true) }
        let (lines, enter) = trailingReturn(typed)
        return (lines, enter, false)
    }

    /// Writes into a field Wingsuit has identified, checking the result exactly; where the field
    /// cannot take the text directly, it is typed key by key, each line break a new line when
    /// `soft`, else a Return asked about where it may send.
    private func write(_ lines: [String], with writer: FocusedWriter, soft: Bool, pointAt: CGPoint?, seen: Sighting) async -> String {
        if let frame = Self.frame(writer.field) { lastTarget = Self.appKitRect(fromAX: frame) }
        if let pointAt { arrive(at: pointAt) }
        cursor?.setTyping(true)
        defer { cursor?.setTyping(false) }
        /// The owner clicked, typed or scrolled since the picture: what the model saw may be gone,
        /// and the keyboard is theirs. Moving the pointer alone does not count.
        func ownerActed() -> Bool { ownerActiveAt().map { $0 > seen.capturedAt } ?? false }
        let search = clickedSearch
        func current() -> Bool {
            !Task.isCancelled && !redirected() && !ownerActed() && (search.map { writer.matchesSearch($0) } ?? true)
        }
        /// Why typing must stop now, or nil to go on. Asked before every character, so the owner
        /// taking over stops it within one, and the model is told how far it got.
        func stop(quick: Bool) -> TypingStop? {
            Self.typingStop(cancelled: Task.isCancelled, redirected: redirected(), ownerActed: ownerActed()) {
                writer.stillFocused(quick: quick)
            }
        }
        let total = Self.typedLength(lines)
        return await writer.insert(lines.joined(separator: "\n"), current: current) {
            let outcome = await Self.typeLines(lines, stop: { stop(quick: true) },
                                               character: { await self.typeCharacter($0) },
                                               newline: { await self.lineBreak(soft: soft, stop: { stop(quick: false) }) })
            guard let reason = outcome.stop else { return nil }
            let line = reason.line(typed: outcome.typed, of: total)
            if reason != .cancelled { interruption = line }
            return line
        }
    }

    /// A line break inside text typed key by key. In an editor that takes several lines it is a
    /// new line, not a send: Shift-Return, the key for a new line that chat boxes and editors
    /// keep apart from sending, without a prompt for each line. Anywhere else it is a Return, asked about where
    /// it may send.
    private func lineBreak(soft: Bool, stop: () -> TypingStop?) async -> TypingStop? {
        if let reason = stop() { return reason }
        if soft {
            if let refusal = await gate(.init(.key, target: .field, ownerWords: ownerWords)) { return .refused(refusal) }
            if let reason = stop() { return reason }
            key(UInt16(kVK_Return), flags: .maskShift)
            return nil
        }
        let app = NSWorkspace.shared.frontmostApplication
        let context = Self.focusContext()
        let input = Self.enterInput(app?.bundleIdentifier ?? "", context: context)
        let review = AskBefore.enter(input, in: app?.localizedName ?? "this app", web: context.inWebArea)
        if let refusal = await gate(input, question: review, no: "Not done: the owner declined Return.",
                                    app: app, role: context.role) {
            return .refused(refusal)
        }
        if let reason = stop() { return reason }
        guard Self.focusContext() == context, controlMode().controlsMac, !protectedKeyboardTarget() else { return .focusMoved }
        key(UInt16(kVK_Return), flags: [])
        return nil
    }

    /// Post plain text on the checked keyboard target. If readback is impossible
    /// the next picture must establish the result before another attempt.
    private func typeByKeys(_ lines: [String], focused: AXUIElement?, facts: FocusFacts, soft: Bool,
                            pointAt: CGPoint?, seen: Sighting, window: CGWindowID?) async -> String {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let before = focused.flatMap(Self.readableText)
        let selection = focused.flatMap { FocusedWriter.selection(of: $0) }
        if let frame = focused.flatMap(Self.frame) { lastTarget = Self.appKitRect(fromAX: frame) }
        if let pointAt { arrive(at: pointAt) }
        cursor?.setTyping(true)
        defer { cursor?.setTyping(false) }
        func ownerActed() -> Bool { ownerActiveAt().map { $0 > seen.capturedAt } ?? false }
        /// The keys still go where they went at the start: the same app in front, no secure
        /// input, Wingsuit not holding the keyboard, and the same element focused when there was one.
        func stillThere() -> Bool {
            guard !Task.isCancelled, !IsSecureEventInputEnabled(), !NSApp.isActive, NSApp.keyWindow == nil,
                  controlMode().controlsMac, seen.stillTargets(front),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == front else { return false }
            if let window, window != front.flatMap(Self.visibleWindow) { return false }
            guard let focused else { return window != nil && Self.focusedElement() == nil }
            guard let now = Self.focusedElement() else { return false }
            return CFEqual(now, focused) && !FocusedWriter.protected(now)
        }
        func stop() -> TypingStop? {
            Self.typingStop(cancelled: Task.isCancelled, redirected: redirected(), ownerActed: ownerActed(), stillFocused: stillThere)
        }
        let total = Self.typedLength(lines)
        if window != nil, stop() != nil { return "Not run: the keyboard target changed before typing. Check the new view." }
        history?.record(.note, "typing key by key: Wingsuit could not identify the field (\(facts.role ?? "no readable focus"))")
        let outcome = await Self.typeLines(lines, stop: stop, character: { await self.typeCharacter($0) },
                                           newline: { await self.lineBreak(soft: soft, stop: stop) })
        if let reason = outcome.stop {
            let line = reason.line(typed: outcome.typed, of: total)
            if reason != .cancelled { interruption = line }
            return FocusedWriter.cutShort(line)
        }
        // The app gets a moment to show the last keys before the field is read back.
        try? await Task.sleep(for: .seconds(Tuning.typedReadBackDelay))
        if let focused, stop() == nil, let after = Self.readableText(focused),
           Self.readBack(lines.joined(separator: "\n"), before: before, after: after, selection: selection) {
            return "Verified: typed \(total) characters key by key, and the field now shows them."
        }
        return "Unverified: typed \(total) characters key by key, but Wingsuit could not read the field back to confirm them. "
            + "Check the next picture before typing any of it again."
    }

    /// The lines to type without the empty ones a trailing line break leaves at the end, and
    /// whether there was one: "query\n" is "query" and then Return. Several line breaks at the
    /// end are one Return, never several sends.
    static func trailingReturn(_ lines: [String]) -> (lines: [String], enter: Bool) {
        var lines = lines
        var enter = false
        while lines.count > 1, lines.last == "" {
            lines.removeLast()
            enter = true
        }
        return (lines, enter)
    }

    /// Whether line breaks inside typed text go in as new lines (Shift-Return) with no question:
    /// only in an editor known to take several lines, and never in Messages or a terminal,
    /// where a line break is a send or a command whatever the modifier.
    static func softLineBreaks(multiline: Bool, bundleID: String?) -> Bool {
        multiline && !terminals.contains(bundleID ?? "") && bundleID != "com.apple.MobileSMS"
    }

    /// Terminals, where Return runs a command.
    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp",
                                         "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
                                         "com.github.wez.wezterm", "com.cmuxterm.app", "com.raphaelamorim.rio"]

    /// What can be told about the focus and the few elements around it, for the key-by-key
    /// fallback. Nothing here is ever any text the field holds.
    struct FocusFacts: Equatable {
        /// Whether any focused element could be read at all.
        var readable = false
        var role: String?
        /// The focus is a place to type (`judged`).
        var takesText = false
        /// Inside a web page.
        var inWebArea = false
        /// It, or an element around it, is a secure field or one for a secret.
        var secret = false
        /// What each element from the focus outwards says about taking text (`TextEvidence`):
        /// the facts the decision was made on, and the diagnostic line.
        var chain: [TextEvidence] = []

        /// The focus is an editor that takes several lines: a text area, or an editable part of
        /// a page or document that is not a single-line field.
        var takesSeveralLines: Bool {
            guard takesText, let role else { return false }
            return role == "AXTextArea" || !["AXTextField", "AXComboBox", "AXSearchField"].contains(role)
        }

        /// The facts a walk out from the focus gives. `chain` runs from the focused element
        /// outwards; `caret` is whether the focus shows a selection at all. A focus that says it
        /// is not editable is no place to type. Inside a web page (where letters can be the
        /// page's shortcuts) the focus is one when it has a text role, or when it or an element
        /// around it up to the page itself says it takes text (`TextEvidence.takesText`); the
        /// nearest that says either way decides, so a part of a page marked not editable inside
        /// an editor is not typed into. A plain selection is not enough there, since a page shows
        /// one in its text too. Outside web pages a caret is enough.
        static func judged(chain: [TextEvidence], caret: Bool = false, secret: Bool = false) -> FocusFacts {
            var facts = FocusFacts(readable: !chain.isEmpty, role: chain.first?.role, secret: secret, chain: chain)
            guard let focus = chain.first else { return facts }
            let web = chain.firstIndex { $0.role == "AXWebArea" }
            facts.inWebArea = web != nil
            if focus.readOnly || chain.contains(where: { $0.protected }) {
                facts.takesText = false
            } else if TextEvidence.textRoles.contains(focus.role ?? "") {
                facts.takesText = true
            } else if let web {
                facts.takesText = chain[...web].first { $0.readOnly || $0.takesText }?.takesText ?? false
            } else if ["AXStaticText", "AXParagraph"].contains(focus.role ?? ""),
                      let editor = chain.dropFirst().first, editor.canSelectAll {
                // Native editors can put focus on the text fragment. Require
                // a directly enclosing writable text control with a movable
                // selection and use its line-break behavior.
                facts.role = editor.role
                facts.takesText = true
            } else {
                facts.takesText = focus.takesText || caret
            }
            return facts
        }

        /// For History when typing is refused: the roles from the focus outwards, whether it is in
        /// a web page and was judged a place to type, and which text attributes each element has
        /// and which can be set. Never any text.
        var diagnostic: String {
            guard readable else { return "no focus could be read" }
            let path = chain.map(\.name).joined(separator: " > ")
            let each = chain.map { "\($0.name): \($0.described)" }.joined(separator: "; ")
            return "\(path) (web page: \(inWebArea ? "yes" : "no"), place to type: \(takesText ? "yes" : "no")); \(each)"
        }
    }

    /// Reads the focus and up to seven elements above it, giving each 50 ms to answer: what each
    /// says about taking text, up to the web page around it (or all of them outside one), and
    /// whether any of them is for a secret.
    static func focusFacts(_ focused: AXUIElement?) -> FocusFacts {
        guard let focused else { return FocusFacts() }
        var range: CFTypeRef?
        let caret = AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &range) == .success
        var chain: [TextEvidence] = []
        var secret = false
        var node: AXUIElement? = focused
        for _ in 0..<8 {
            guard let element = node else { break }
            AXUIElementSetMessagingTimeout(element, 0.05)
            // Past the page itself only the role matters (for a secret field around it).
            let pastPage = chain.contains { $0.role == "AXWebArea" }
            let evidence = pastPage
                ? TextEvidence(role: string(element, kAXRoleAttribute), subrole: string(element, kAXSubroleAttribute))
                : TextEvidence.read(element, listing: true)
            chain.append(evidence)
            if evidence.protectedContent || evidence.subrole == kAXSecureTextFieldSubrole as String
                || (evidence.role.map(TextEvidence.textRoles.contains) == true && Secrets.field(fieldWords(element)) != nil) {
                secret = true
            }
            if evidence.role == kAXWindowRole as String || evidence.role == kAXApplicationRole as String { break }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            // The type was checked just above.
            node = (parent as! AXUIElement)
        }
        return FocusFacts.judged(chain: chain, caret: caret, secret: secret)
    }

    /// The text an element shows, when Accessibility gives it: its value, or the characters of a
    /// rich editor that only gives them by range.
    static func readableText(_ element: AXUIElement) -> String? {
        if let value = string(element, kAXValueAttribute) { return value }
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &raw) == .success,
              let count = raw as? Int, (0...250_000).contains(count) else { return nil }
        var range = CFRange(location: 0, length: count)
        guard let wanted = AXValueCreate(.cfRange, &range) else { return nil }
        var text: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, wanted, &text) == .success
        else { return nil }
        return text as? String
    }

    /// A matching substring alone is not evidence. Check both sides of the edit even
    /// when the field exposes no numeric caret. A missing baseline remains unverified.
    static func readBack(_ typed: String, before: String?, after: String, selection: NSRange? = nil) -> Bool {
        guard let before, !typed.isEmpty else { return false }
        if let selection {
            return FieldEdit(before: before, selection: selection, inserting: typed)?.matches(after) == true
        }
        return EditorKind.inserted(typed, before: before, after: after)
    }

    enum TypingStop: Equatable {
        /// The owner clicked, typed or scrolled meanwhile.
        case owner
        /// The field with the keyboard is no longer the one typing began in.
        case focusMoved
        /// The owner added to or changed the request.
        case redirected
        /// The task was stopped.
        case cancelled
        /// A Return was not pressed; the text says why.
        case refused(String)

        /// "Typed 12 of 40 characters, then the owner took over.", for the model.
        func line(typed: Int, of total: Int) -> String {
            let so = "Typed \(typed) of \(total) characters"
            switch self {
            case .owner: return "\(so), then the owner took over."
            case .focusMoved: return "\(so), then the field with the keyboard changed."
            case .redirected: return "\(so), then the owner changed the request."
            case .cancelled: return "Stopped after typing \(typed) of \(total) characters."
            case .refused(let why):
                let reason = why.hasPrefix("Not done: ") ? String(why.dropFirst("Not done: ".count)) : why
                return "\(so), then stopped at a line break: \(reason)"
            }
        }
    }

    /// Why typing must stop before the next key, most important first: the task stopped, the
    /// owner changed the request, the owner clicked, typed or scrolled, or the field lost the
    /// keyboard (asked last, since it asks the app). Nil to go on.
    static func typingStop(cancelled: Bool, redirected: Bool, ownerActed: Bool, stillFocused: () -> Bool) -> TypingStop? {
        if cancelled { return .cancelled }
        if redirected { return .redirected }
        if ownerActed { return .owner }
        return stillFocused() ? nil : .focusMoved
    }

    /// How many characters the lines are when typed, each line break counted as one.
    static func typedLength(_ lines: [String]) -> Int {
        lines.reduce(0) { $0 + $1.count } + max(0, lines.count - 1)
    }

    /// Types the lines in order with a line break between them, asking `stop` before every
    /// character and line break. Returns how many characters went out (a line break is one) and
    /// why it stopped early, if it did.
    static func typeLines(_ lines: [String], stop: () -> TypingStop?, character: (Character) async -> Void,
                          newline: () async -> TypingStop?) async -> (typed: Int, stop: TypingStop?) {
        var typed = 0
        for (index, line) in lines.enumerated() {
            if index > 0 {
                if let reason = stop() { return (typed, reason) }
                if let reason = await newline() { return (typed, reason) }
                typed += 1
            }
            for item in line {
                if let reason = stop() { return (typed, reason) }
                await character(item)
                typed += 1
            }
        }
        return (typed, nil)
    }

    /// The text as the lines to type, with a Return between each. Every kind of line break
    /// (LF, CR, CRLF, the Unicode line and paragraph separators) and Enter (U+0003) becomes such a
    /// Return, because apps and web pages treat each of them as Return: typed as a character they
    /// would send or submit without the question Return needs. Nil when the text holds any other
    /// control character (tab aside), which could likewise act as a key.
    static func typedLines(_ text: String) -> [String]? {
        var lines: [String.UnicodeScalarView] = [String.UnicodeScalarView()]
        var afterCarriageReturn = false
        for scalar in text.unicodeScalars {
            let value = scalar.value
            defer { afterCarriageReturn = value == 0x0D }
            // The line feed of a CRLF belongs to the carriage return just before it.
            if value == 0x0A, afterCarriageReturn { continue }
            switch value {
            case 0x0A...0x0D, 0x03, 0x85, 0x2028, 0x2029:
                lines.append(String.UnicodeScalarView())
            case 0x09:
                lines[lines.count - 1].append(scalar)
            case 0x00..<0x20, 0x7F...0x9F:
                return nil
            default:
                lines[lines.count - 1].append(scalar)
            }
        }
        return lines.map(String.init)
    }

    /// Types one character as its own key event (some apps drop longer strings), then gives the
    /// app a moment. The caller checks before each one whether to go on.
    private func typeCharacter(_ character: Character) async {
        guard !Task.isCancelled else { return }
        let units = Array(String(character).utf16)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return }
            event.flags = []
            units.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
            Self.markPosted()
            event.post(tap: .cghidEventTap)
            track(key: 0, name: "a typed character's key", down: down)
        }
        try? await Task.sleep(for: .milliseconds(4))
    }

    private static let browserIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome",
        "org.mozilla.firefox", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "com.brave.Browser", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "com.operasoftware.Opera"
    ]

    /// Pass only local observations to the policy. The model cannot supply
    /// the app category or evidence for a particular editor or menu item.
    static func shortcutInput(_ name: String, flags: CGEventFlags, appID: String?,
                              editor: Bool = false, draft: Bool = false,
                              activation: ConsequenceGate.Target? = nil) -> ConsequenceGate.Input {
        let canQuit = appID.map { !$0.isEmpty && !isOwnersAlone($0) && !otherAgents.contains($0)
            && !["com.apple.finder", "com.apple.dock", "com.apple.loginwindow"].contains($0) } ?? false
        return ConsequenceGate.shortcut(name, flags: flags, browser: browserIDs.contains(appID ?? ""),
                                        canQuit: canQuit, editor: editor, draft: draft, activation: activation)
    }

    static func needsShortcutApproval(_ name: String, flags: CGEventFlags, appID: String? = nil) -> Bool {
        ConsequenceGate.decide(shortcutInput(name, flags: flags, appID: appID)) == .ask
    }

    private func protectedKeyboardTarget(allowMissingFocus: Bool = false) -> Bool {
        if dryRun { return false }
        guard let focus = Self.focusedElement() else { return !allowMissingFocus || IsSecureEventInputEnabled() }
        return IsSecureEventInputEnabled() || Self.focusedIsSecure() || Self.focusFacts(focus).secret
            || Secrets.field(Self.fieldWords(focus)) != nil
    }

    /// A task-local proof is required for cleanup. Neither tool arguments nor
    /// a planner's description can turn an arbitrary shortcut into navigation.
    func restoreWorkspace(_ command: TaskWorkspace.Cleanup, seen: Sighting) async -> Bool {
        guard !dryRun, !Task.isCancelled, !redirected(), command.current(in: seen, executor: self) else { return false }
        let result = await press(command.keys, seen: seen, cleanup: command)
        let released = releaseHeld()
        let posted = result == "Pressed \(command.keys)." && released.isEmpty
        history?.record(.action, "workspace · \(command.keys) · \(posted ? "attempted" : "incomplete")")
        return posted
    }

    private func press(_ keys: String, seen: Sighting, expectedField: AXUIElement? = nil,
                       requestedCommand: String? = nil, effect: String? = nil, cleanup: TaskWorkspace.Cleanup? = nil) async -> String {
        let parts = keys.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let name = parts.last, let code = Self.keyCodes[name] else { return "Not done: \(keys) is not a key I know." }
        var flags: CGEventFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return "Not done: \(modifier) is not a modifier I know."
            }
        }
        let original = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Before anything reads the focus, as for typing: the keys must not go into Wingsuit's bar.
        if let refusal = await ownKeyboardRefusal() { return refusal }
        if !(dryRun && selfTestIgnoresAppInFront),
           let refusal = await keyboardAppRefusal(focused: Self.focusedElement(), pointAt: nil, action: .key) { return refusal }
        guard !protectedKeyboardTarget(allowMissingFocus: true) else {
            return await gate(.init(.key, target: .field, evidence: .protectedInput),
                              blocked: "Not done: the focused field is protected.") ?? Self.stopped
        }
        let editingSearch = SearchTarget.keepsField(key: name, flags: flags)
        let search = !dryRun && editingSearch ? clickedSearch : nil
        if let search, !Self.focusedSearchMatches(search, in: seen) { return Self.searchMoved }
        var reviewed: TerminalPrompt?
        var selectAll: FocusedWriter?
        var menu: AskBefore.MenuShortcut?
        let front = dryRun && selfTestIgnoresAppInFront ? nil : NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName ?? "this app"
        let bundle = front?.bundleIdentifier ?? ""
        var input: ConsequenceGate.Input
        var observed: ConsequenceGate.Target?
        let question: Approval
        let mayActivate = ["enter", "return", "space"].contains(name)
        let focus = dryRun ? nil : Self.focusedElement()
        let fallback = focus == nil && !dryRun ? original.flatMap(Self.visibleWindow) : nil
        let context = mayActivate && !dryRun ? Self.focusContext() : FocusContext()
        if let cleanup {
            guard keys == cleanup.keys, flags == .maskCommand, focus != nil,
                  seen.stillTargets(original), original == cleanup.pid else { return Self.stopped }
            input = .init(.key, target: .navigation)
            question = AskBefore.shortcut(parts, in: appName, target: input.target)
        } else if !dryRun, focus == nil, typedCommand == nil, expectedField == nil, requestedCommand == nil,
                  Self.terminals.contains(bundle), TerminalPrompt.canRun(name, flags: flags) {
            input = .init(.enter, target: .terminal, evidence: .missing)
            question = TerminalPrompt.review(app: appName, line: nil,
                                             shortcut: flags.isEmpty ? nil : parts.joined(separator: "+"), verified: false)
        } else if !dryRun, TerminalPrompt.canRun(name, flags: flags),
           let app = front, Self.terminals.contains(bundle) {
            guard let prompt = terminalPrompt(), prompt.pid == app.processIdentifier, expectedField == nil,
                  typedCommand == nil || typedCommand?.prompt == prompt else {
                typedCommand = nil
                return "Not done: terminal prompt changed. Check the new view."
            }
            reviewed = prompt
            let line = typedCommand?.line
            if let requestedCommand, let line, !line.utf8.elementsEqual(requestedCommand.utf8) {
                typedCommand = nil
                return "Not done: terminal line does not match the requested command. Recheck the entire prompt."
            }
            let shortcut = flags.isEmpty ? nil : parts.joined(separator: "+")
            let verified = typedCommand?.verified == true
            input = ConsequenceGate.terminal(line: line, ownerWords: ownerWords, shortcut: shortcut,
                                              requestedCommand: requestedCommand, verified: verified)
            question = TerminalPrompt.review(app: appName, line: line, shortcut: shortcut, verified: verified)
        } else if requestedCommand != nil || (typedCommand != nil && TerminalPrompt.canRun(name, flags: flags)) {
            typedCommand = nil
            return "Not done: terminal focus changed. Check the new view."
        } else if (name == "return" || name == "enter") && (flags.isEmpty || flags == .maskCommand) {
            input = Self.enterInput(bundle, context: context, command: flags == .maskCommand)
            observed = input.target
            input = ConsequenceGate.keyEffect(input, effect: effect)
            question = AskBefore.enter(input, in: appName, web: context.inWebArea, command: flags == .maskCommand)
        } else {
            if !dryRun, flags == .maskCommand, name == "a", !Self.terminals.contains(bundle), let focus,
               case let .writer(writer) = FocusedWriter.resolve(focus), writer.canSelectAll() {
                selectAll = writer
            } else if !dryRun, flags == .maskCommand, name == "n", let pid = original, seen.stillTargets(pid) {
                menu = AskBefore.draftShortcut(pid: pid, key: code)
            } else if !dryRun, flags.isEmpty, name == "space", !Self.terminals.contains(bundle),
                      let pid = original, seen.stillTargets(pid), ConsequenceGate.permitsPlaybackBinding(context) {
                menu = AskBefore.playbackShortcut(pid: pid, key: code)
            }
            let activation: ConsequenceGate.Target? = name == "space" && menu != nil ? .playback : context.activation
            input = Self.shortcutInput(name, flags: flags, appID: bundle, editor: selectAll != nil,
                                       draft: name == "n" && menu != nil, activation: activation)
            observed = input.target
            input = ConsequenceGate.keyEffect(input, effect: effect)
            question = AskBefore.shortcut(parts, in: appName, target: input.target)
        }
        let declined = input.target == .send ? "Not done: the owner said no." : "Not done: the owner declined the key press."
        let checked = ConsequenceGate.playback(input, effect: effect, title: menu?.binding.title ?? context.playbackTitle)
        if let refusal = await gate(checked, question: question, no: declined,
                                    blocked: ConsequenceGate.playbackConflict(checked, effect: effect)
                                        ?? "Not done: the owner must complete this action.",
                                    app: front, role: context.role, observed: observed) {
            if reviewed != nil { typedCommand = nil }
            return refusal
        }
        guard dryRun || (original != nil && original == NSWorkspace.shared.frontmostApplication?.processIdentifier)
        else { return "Not done: the front app changed. Check the new view." }
        guard !protectedKeyboardTarget(allowMissingFocus: fallback != nil) else { return "Not done: the focused field changed or is protected." }
        if Task.isCancelled || redirected() { return Self.stopped }
        if dryRun { return "Would press \(keys)." }
        guard controlMode().controlsMac else { return Self.stopped }
        guard focus.map(ControlIdentity.init) == Self.focusedElement().map(ControlIdentity.init),
              focus != nil || (fallback != nil && fallback == original.flatMap(Self.visibleWindow)),
              seen.stillTargets(original), !(ownerActiveAt().map { $0 > seen.capturedAt } ?? false),
              !mayActivate || Self.focusContext() == context else {
            typedCommand = nil
            return "Not done: the keyboard target changed. Check the new view."
        }
        if let expectedField {
            guard let current = Self.focusedElement(), CFEqual(expectedField, current) else {
                return "Not done: field focus changed before Return."
            }
        }
        if let selectAll, !selectAll.canSelectAll() || !seen.stillTargets(original)
            || (ownerActiveAt().map { $0 > seen.capturedAt } ?? false) {
            return "Not done: the editor changed before Select All. Check the field again."
        }
        if let menu {
            guard menu.current(key: code), seen.stillTargets(menu.pid),
                  !(ownerActiveAt().map { $0 > seen.capturedAt } ?? false), !redirected(),
                  !Task.isCancelled, controlMode().controlsMac, !IsSecureEventInputEnabled() else {
                return "Not done: the shortcut or its target changed. Look again before continuing."
            }
        }
        if let reviewed, reviewed != terminalPrompt() {
            typedCommand = nil
            return "Not done: terminal prompt changed. Check the new view."
        }
        if let search, !Self.focusedSearchMatches(search, in: seen) { return Self.searchMoved }
        if let cleanup {
            guard cleanup.current(in: seen, executor: self), !Task.isCancelled, !redirected(),
                  controlMode().controlsMac, !IsSecureEventInputEnabled() else { return Self.stopped }
        }
        // No wait here: the next look at the screen waits for it to settle.
        key(code, flags: flags)
        if !editingSearch { clickedSearch = nil }
        // Any key in a terminal can change its line (Return runs it, an arrow recalls another),
        // so what Wingsuit typed is no longer known to be what is there.
        typedCommand = nil
        return "Pressed \(keys)."
    }

    private static func enterInput(_ bundle: String, context: FocusContext, command: Bool = false) -> ConsequenceGate.Input {
        ConsequenceGate.enter(context, terminal: terminals.contains(bundle),
                              messaging: bundle == "com.apple.MobileSMS", command: command)
    }

    static func returnQuestion(bundleID: String, appName: String?, context: FocusContext) -> Approval? {
        let input = enterInput(bundleID, context: context)
        guard ConsequenceGate.decide(input) == .ask else { return nil }
        return AskBefore.enter(input, in: appName ?? "this app", web: context.inWebArea)
    }

    private func key(_ code: UInt16, flags: CGEventFlags) {
        // A stopped task never posts anything, whatever stage it was at when it was stopped.
        guard !Task.isCancelled else { return }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
            Self.markPosted()
            event.post(tap: .cghidEventTap)
            track(key: code, down: down)
        }
    }

    /// Notes a key Wingsuit pressed down (or let go of), for `releaseHeld`. `name` is given for a
    /// typed character, whose key code says nothing.
    private func track(key code: UInt16, name given: String? = nil, down: Bool) {
        let name = given
            ?? Self.keyCodes.first { $0.value == code && $0.key.count > 1 }.map { "the \($0.key) key" }
            ?? Self.keyCodes.first { $0.value == code }.map { "the \($0.key.uppercased()) key" } ?? "a key"
        guard down else {
            held[name] = nil
            return
        }
        held[name] = { [source] in
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return }
            event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
            Self.markPosted()
            event.post(tap: .cghidEventTap)
        }
    }

    static let keyCodes: [String: UInt16] = {
        var codes: [String: UInt16] = [
            "return": UInt16(kVK_Return), "enter": UInt16(kVK_Return), "tab": UInt16(kVK_Tab), "space": UInt16(kVK_Space),
            "delete": UInt16(kVK_Delete), "backspace": UInt16(kVK_Delete), "forwarddelete": UInt16(kVK_ForwardDelete),
            "escape": UInt16(kVK_Escape), "esc": UInt16(kVK_Escape), "left": UInt16(kVK_LeftArrow), "right": UInt16(kVK_RightArrow),
            "up": UInt16(kVK_UpArrow), "down": UInt16(kVK_DownArrow), "home": UInt16(kVK_Home), "end": UInt16(kVK_End),
            "pageup": UInt16(kVK_PageUp), "pagedown": UInt16(kVK_PageDown),
            "-": UInt16(kVK_ANSI_Minus), "=": UInt16(kVK_ANSI_Equal), "[": UInt16(kVK_ANSI_LeftBracket), "]": UInt16(kVK_ANSI_RightBracket),
            ";": UInt16(kVK_ANSI_Semicolon), "'": UInt16(kVK_ANSI_Quote), ",": UInt16(kVK_ANSI_Comma), ".": UInt16(kVK_ANSI_Period),
            "/": UInt16(kVK_ANSI_Slash), "\\": UInt16(kVK_ANSI_Backslash), "`": UInt16(kVK_ANSI_Grave),
        ]
        let letters: [(String, Int)] = [("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
            ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J), ("k", kVK_ANSI_K),
            ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O), ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q),
            ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T), ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W),
            ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y), ("z", kVK_ANSI_Z), ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2),
            ("3", kVK_ANSI_3), ("4", kVK_ANSI_4), ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8),
            ("9", kVK_ANSI_9)]
        for (name, code) in letters { codes[name] = UInt16(code) }
        return codes
    }()

    // MARK: - What is on screen

    /// An immutable reference used only for equality during this task. Never serialized or
    /// sent to a model. An identically labelled control can replace another at the same point.
    struct ControlIdentity: @unchecked Sendable, Equatable {
        fileprivate let reference: AXUIElement
        init(_ reference: AXUIElement) { self.reference = reference }
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.reference, rhs.reference) }
    }

    struct SearchTarget: Equatable {
        let field: ControlIdentity
        let pid: pid_t
        let window: ControlIdentity?

        static func isSearch(role: String, subrole: String?) -> Bool {
            role == "AXSearchField" || (["AXTextField", "AXComboBox"].contains(role) && subrole == "AXSearchField")
        }

        static func keepsField(key: String, flags: CGEventFlags) -> Bool {
            if key == "a", flags == .maskCommand { return true }
            return ["delete", "backspace", "forwarddelete", "left", "right", "home", "end"].contains(key)
        }

        func accepts(_ current: SearchTarget?, enabled: Bool?, kind: EditorKind) -> Bool {
            pid > 0 && window != nil && self == current && enabled == true && kind == .singleLine
        }
    }

    private static func searchTarget(of hit: Element?) -> SearchTarget? {
        guard let hit, let identity = hit.identity,
              ["AXSearchField", "AXTextField", "AXComboBox"].contains(hit.role),
              SearchTarget.isSearch(role: hit.role, subrole: string(identity.reference, kAXSubroleAttribute))
        else { return nil }
        return SearchTarget(field: identity, pid: hit.pid,
                            window: FocusedWriter.searchWindow(of: identity.reference, pid: hit.pid))
    }

    private static func focusedSearchMatches(_ search: SearchTarget, in seen: Sighting) -> Bool {
        guard seen.stillTargets(search.pid), let focus = focusedElement(),
              search.field == ControlIdentity(focus), case let .writer(writer) = FocusedWriter.resolve(focus)
        else { return false }
        return writer.matchesSearch(search)
    }

    /// The navigation helper can act only on the exact control that informed its proposal.
    struct DriverTarget {
        let mark: Mark
        let pid: pid_t

        func accepts(_ tool: String, arguments: ActionArguments) -> Bool {
            tool == "click" && arguments.x == Double(mark.center.x) && arguments.y == Double(mark.center.y)
                && (arguments.button ?? "left") == "left" && (arguments.clicks ?? 1) == 1
                && arguments.next_control == nil && arguments.effect == nil
        }

        func matches(_ element: Element?) -> Bool {
            guard let element else { return false }
            return element.pid == pid && element.label == mark.label && mark.identity == element.identity
                && element.navigationRole == mark.role
        }

        func matches(_ element: Element?, in seen: Sighting) -> Bool {
            guard seen.stillTargets(pid), matches(element), let frame = element?.frame,
                  frame.width > 1, frame.height > 1 else { return false }
            return seen.pixel(CGPoint(x: frame.midX, y: frame.midY)) == mark.center
        }
    }

    /// A control under a point, read with Accessibility.
    struct Element {
        let role: String
        let label: String
        /// The process the control belongs to.
        var pid: pid_t = 0
        /// Where it is, in AppKit global points, when that could be read.
        var frame: CGRect?
        var enabled: Bool?
        var identity: ControlIdentity?

        static let navigationRoles = [
            "AXButton": "button", "AXLink": "link", "AXRadioButton": "radio button",
            "AXMenuButton": "menu button", "AXPopUpButton": "pop-up menu",
            "AXDisclosureTriangle": "disclosure triangle"
        ]

        static let markRoles = navigationRoles.merging([
            "AXTextField": "text field", "AXTextArea": "text area", "AXCheckBox": "checkbox",
            "AXComboBox": "combo box", "AXSlider": "slider", "AXSearchField": "search field"
        ]) { navigation, _ in navigation }
        static let reviewRoles = markRoles.merging([
            "AXMenuItem": "menu item", "AXRow": "row", "AXCell": "cell",
            "AXWebArea": "web area", "AXScrollArea": "scroll area", "AXWindow": "window"
        ]) { mark, _ in mark }

        /// Unknown enablement, a truncated label, or any consequential verb prevents a
        /// follow-up. Apply the button policy even to radio and disclosure controls.
        var navigationRole: String? {
            guard pid > 0, enabled == true, let role = Self.navigationRoles[role],
                  (2..<40).contains(label.count), !label.contains(where: \.isNewline),
                  label == label.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return nil }
            return gateTarget.opensView && !protectedInput ? role : nil
        }

        var protectedInput = false
        var structure: ConsequenceGate.Structure = .unspecified
        var fullLabelTarget: ConsequenceGate.Target?
        var gateTarget: ConsequenceGate.Target {
            fullLabelTarget ?? ConsequenceGate.target(role: role, label: label, structure: structure)
        }
        static let containerRoles: Set<String> = ["AXScrollArea", "AXGroup", "AXWebArea"]
        var isContainer: Bool { Self.containerRoles.contains(role) }

        var isOwnersToClick: Bool { gateTarget == .purchase || gateTarget == .permanentDeletion }

        var description: String { label.isEmpty ? "a \(role.replacingOccurrences(of: "AX", with: "").lowercased())" : "\u{201C}\(label)\u{201D}" }

        /// Buttons and menu items whose name says they send, submit, buy, delete or post.
        /// Classify independently of the model's description.
        var approvalKind: Approval.Kind {
            switch gateTarget {
            case .send: .sending
            case .delete, .permanentDeletion: .deleting
            default: .other
            }
        }

        /// Only a short, known verb can appear on the action button. The question
        /// keeps the full Accessibility label, including its target.
        var approvalVerb: String {
            let first = label.lowercased().split(whereSeparator: { !$0.isLetter }).first
            switch first {
            case "send", "post", "submit", "publish", "share", "reply", "install", "delete", "remove":
                return String(first ?? "").capitalized
            default: return "Confirm"
            }
        }

        var isConsequential: Bool {
            ConsequenceGate.decide(ConsequenceGate.click(self)) != .allow
        }
    }

    /// AX hit tests often return the glyph or text inside a button. Use the
    /// actionable parent only when it belongs to the same app and covers the
    /// same point. A generic container elsewhere in the tree is not evidence.
    private static func enclosingControl(_ hit: AXUIElement, at spot: CGPoint) -> AXUIElement {
        var node = hit
        var owner: pid_t = 0
        guard AXUIElementGetPid(node, &owner) == .success, owner > 0 else { return hit }
        for _ in 0..<3 {
            guard let role = string(node, kAXRoleAttribute),
                  ["AXImage", "AXStaticText", "AXGroup"].contains(role) else { break }
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { break }
            node = raw as! AXUIElement
            AXUIElementSetMessagingTimeout(node, 0.05)
            var pid: pid_t = 0
            guard AXUIElementGetPid(node, &pid) == .success, pid == owner else { break }
            let parent = string(node, kAXRoleAttribute) ?? ""
            if Element.navigationRoles[parent] != nil || parent == "AXMenuItem" || TextEvidence.textRoles.contains(parent) {
                return frame(node)?.contains(spot) == true ? node : hit
            }
        }
        return hit
    }

    /// Only actual AX relationships count. A button beside a filter, a
    /// suggestive title, or a model claiming "filter" cannot establish reset.
    private static func structure(of element: AXUIElement, role: String, label: String) -> ConsequenceGate.Structure {
        if role == "AXLink" {
            let url = AskBefore.attribute(element, kAXURLAttribute) as? URL
            return url?.scheme == "http" || url?.scheme == "https" ? .webLink : .unspecified
        }
        guard role == "AXButton" else { return .unspecified }
        if let top = AskBefore.related(element, kAXTopLevelUIElementAttribute),
           let primary = AskBefore.related(top, kAXDefaultButtonAttribute), CFEqual(primary, element) {
            return .defaultButton
        }
        guard let parent = AskBefore.related(element, kAXParentAttribute),
              let parentRole = string(parent, kAXRoleAttribute) else { return .unspecified }
        if parentRole == "AXTabGroup", let tabs = AskBefore.attribute(parent, kAXTabsAttribute) as? [AXUIElement],
           tabs.contains(where: { CFEqual($0, element) }) { return .tab }
        if SearchTarget.isSearch(role: parentRole, subrole: string(parent, kAXSubroleAttribute)),
           let clear = AskBefore.related(parent, kAXClearButtonAttribute), CFEqual(clear, element) {
            return .searchReset
        }
        if ConsequenceGate.playbackTitles.contains(label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            var actions: CFArray?
            if AXUIElementCopyActionNames(element, &actions) == .success,
               (actions as? [String])?.contains(kAXPressAction as String) == true { return .pressButton }
        }
        return .unspecified
    }

    static func element(at point: CGPoint) -> Element? {
        let spot = cgPoint(point)
        var leaf: AXUIElement?
        // Asked of the app whose window is on top at the point, leaving Wingsuit's own windows
        // out: the model never sees them, so a spot it picks under the bar means the app beneath.
        // Asking the whole system instead found Wingsuit's bar whenever it had not yet left the
        // screen, and the action was refused as being in Wingsuit.
        if let pid = appBeneath(at: spot) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            if AXUIElementCopyElementAtPosition(app, Float(spot.x), Float(spot.y), &leaf) != .success { leaf = nil }
        }
        // The menu bar and some system surfaces answer only the system-wide lookup; anything of
        // Wingsuit's it finds is set aside, never taken as the app an action is for.
        if leaf == nil {
            var any: AXUIElement?
            if AXUIElementCopyElementAtPosition(systemWide(), Float(spot.x), Float(spot.y), &any) == .success, let any {
                var owner: pid_t = 0
                if AXUIElementGetPid(any, &owner) == .success, owner != getpid() { leaf = any }
            }
        }
        guard let hit = leaf else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.05)
        let found = enclosingControl(hit, at: spot)
        let direct = describeHit(found)
        guard direct.isContainer, direct.gateTarget == .unknown, !direct.protectedInput,
              direct.enabled != false, direct.pid > 0, direct.frame?.contains(point) == true,
              let child = controlInside(found, pid: direct.pid, at: spot) else { return direct }
        let result = describeHit(child)
        guard result.pid == direct.pid, result.frame?.contains(point) == true else { return direct }
        return result
    }

    /// A scroll view can be the only hit returned by the application's AX bridge.
    /// A second, more precise hit needs a path back to that exact view. Without
    /// one, descend a unique chain of visible bounds, never a nearby label.
    private static func controlInside(_ view: AXUIElement, pid: pid_t, at spot: CGPoint) -> AXUIElement? {
        let deadline = ContinuousClock.now + .milliseconds(70)
        func current(_ node: AXUIElement) -> Bool {
            AXUIElementSetMessagingTimeout(node, 0.012)
            var owner: pid_t = 0
            return !Task.isCancelled && ContinuousClock.now < deadline &&
                AXUIElementGetPid(node, &owner) == .success && owner == pid
        }
        func isControl(_ role: String) -> Bool {
            Element.navigationRoles[role] != nil || TextEvidence.textRoles.contains(role) || role == "AXMenuItem"
        }
        var other: AXUIElement?
        let lookup = AXUIElementCopyElementAtPosition(systemWide(timeout: 0.03), Float(spot.x), Float(spot.y), &other)
        _ = systemWide()
        if lookup == .success,
           let other, !CFEqual(other, view), current(other) {
            let candidate = enclosingControl(other, at: spot)
            if current(candidate), isControl(string(candidate, kAXRoleAttribute) ?? ""), frame(candidate)?.contains(spot) == true {
                var node = candidate
                for _ in 0..<12 {
                    guard current(node), let parent = AskBefore.related(node, kAXParentAttribute) else { break }
                    if CFEqual(parent, view) { return candidate }
                    node = parent
                }
            }
        }
        var node = view
        var remaining = 80
        for _ in 0..<12 {
            guard current(node), remaining > 0 else { return nil }
            var raw: CFArray?
            var error = AXUIElementCopyAttributeValues(node, kAXVisibleChildrenAttribute as CFString, 0, remaining + 1, &raw)
            if error == .attributeUnsupported || error == .noValue {
                error = AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, remaining + 1, &raw)
            }
            guard error == .success, let children = raw as? [AXUIElement], children.count <= remaining,
                  let child = uniqueChild(in: children, at: spot, bounds: { current($0) ? frame($0) : nil }),
                  current(child), let role = string(child, kAXRoleAttribute),
                  AskBefore.attribute(child, "AXHidden") as? Bool != true else { return nil }
            if isControl(role) { return child }
            guard Element.containerRoles.contains(role) || ["AXTable", "AXList", "AXRow", "AXCell"].contains(role),
                  AskBefore.attribute(child, kAXEnabledAttribute) as? Bool != false,
                  AskBefore.attribute(child, "AXProtectedContent") as? Bool != true else { return nil }
            remaining -= children.count
            node = child
        }
        return nil
    }

    /// Overlap, an unreadable sibling or an exhausted time budget leaves the hit
    /// unresolved. Checking the entire set avoids choosing by traversal order.
    static func uniqueChild<Node>(in children: [Node], at spot: CGPoint, bounds: (Node) -> CGRect?) -> Node? {
        var hit: Node?
        for child in children {
            guard let rect = bounds(child), rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { return nil }
            if rect.contains(spot) {
                guard hit == nil else { return nil }
                hit = child
            }
        }
        return hit
    }

    private static func describeHit(_ found: AXUIElement) -> Element {
        let role = string(found, kAXRoleAttribute) ?? ""
        var protection: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(found, "AXProtectedContent" as CFString, &protection)
        let protectedInput = string(found, kAXSubroleAttribute) == kAXSecureTextFieldSubrole as String
            || (protection as? Bool) == true
        let names = TextEvidence.textRoles.contains(role) || protectedInput
            ? [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute]
            : [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute]
        let label = names
            .lazy.compactMap { string(found, $0) }.first { !$0.isEmpty } ?? ""
        var pid: pid_t = 0
        _ = AXUIElementGetPid(found, &pid)
        var enabled: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(found, kAXEnabledAttribute as CFString, &enabled)
        let structure = structure(of: found, role: role, label: label)
        return Element(role: role, label: String(label.prefix(60)), pid: pid, frame: frame(found).map(appKitRect(fromAX:)),
                       enabled: enabled as? Bool, identity: ControlIdentity(found), protectedInput: protectedInput,
                       structure: structure, fullLabelTarget: ConsequenceGate.target(role: role, label: label, structure: structure))
    }

    /// The process of the topmost window at a point (screen coordinates, top left origin) that is
    /// not Wingsuit's own, from the window server's list, front to back. Nil when none is found.
    static func appBeneath(at spot: CGPoint) -> pid_t? {
        let own = getpid()
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (window[kCGWindowBounds as String] as? NSDictionary)
                    .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  bounds.contains(spot) else { continue }
            return pid
        }
        return nil
    }

    /// The system-wide element, with a short timeout. Asking it for the focused element asks the
    /// focused app, and a hung app must not hold Wingsuit's main thread (Stop included) for the
    /// default six seconds. macOS applies a timeout set on this element to every element of this
    /// process that has none of its own; the ones that matter set their own 50 ms. Pointing's
    /// lookups ask with a shorter `timeout`, and call this again after to put 0.25 s back.
    static func systemWide(timeout: Float = 0.25) -> AXUIElement {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        return system
    }

    /// The element with the keyboard focus, if Accessibility can read it.
    static func focusedElement() -> AXUIElement? {
        func focus(in owner: AXUIElement) -> AXUIElement? {
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(owner, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
            let element = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.05)
            return element
        }
        if let systemFocus = focus(in: systemWide()) { return systemFocus }
        // Some apps expose focus only on their own accessibility object.
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() else { return nil }
        let application = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.05)
        guard let local = focus(in: application), app(owning: local)?.processIdentifier == front.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == front.processIdentifier else { return nil }
        return local
    }

    /// Where the keyboard focus is, for deciding whether Return could send or submit.
    struct FocusContext: Equatable {
        var role: String?
        var activation: ConsequenceGate.Target?
        /// Reject a toggle that changed from pause to play before the key lands.
        var playbackTitle: String?
        /// Inside a web page: Return in any of its fields can submit a form.
        var inWebArea = false
        var inToolbar = false
        /// Inside a window for writing a message (a new message, a reply).
        var inCompose = false
        /// A search field: Return there only searches.
        var isSearch = false
        /// Whether the walk up from the focus got to its window or to the top of its app. When it
        /// did not (no focus could be read, a question went unanswered, or the levels ran out), what
        /// Return would do there is unknown.
        var known = false
    }

    /// One walk up from the focused element, at most 24 levels (form fields in web apps sit deep
    /// inside nested groups), giving each app 50 ms to answer each question so a busy app cannot
    /// hold the action up.
    static func focusContext() -> FocusContext {
        var context = FocusContext()
        guard var element = focusedElement() else { return context }
        context.role = string(element, kAXRoleAttribute)
        func activation(_ button: AXUIElement, structure: ConsequenceGate.Structure = .unspecified) -> ConsequenceGate.Target {
            let label = string(button, kAXTitleAttribute) ?? string(button, kAXDescriptionAttribute) ?? ""
            let kind = ConsequenceGate.target(role: "AXButton", label: label, structure: structure)
            return kind == .navigation ? .unknown : kind
        }
        if ["AXButton", "AXMenuItem", "AXLink", "AXMenuButton", "AXPopUpButton"].contains(context.role ?? "") {
            context.activation = activation(element)
            if context.role == "AXButton", context.activation == .unknown,
               AskBefore.attribute(element, kAXEnabledAttribute) as? Bool == true {
                let title = string(element, kAXTitleAttribute) ?? ""
                let label = title.isEmpty ? string(element, kAXDescriptionAttribute) ?? "" : title
                if structure(of: element, role: "AXButton", label: label) == .pressButton {
                    context.activation = .playback
                    context.playbackTitle = label
                }
            }
        }
        // A search field, by its role or its subrole: Return there searches, nothing more.
        let subrole = string(element, kAXSubroleAttribute) ?? ""
        context.isSearch = context.role == "AXSearchField" || subrole == "AXSearchField"
        var role = context.role
        let compose = "^(new message|new email|compose|reply|re:|fwd?:|aw:|wg:)|\\b(new message|compose|draft)\\b"
        for _ in 0..<24 {
            // Every element has a role; one that cannot be read did not answer in time.
            guard let current = role else { break }
            if current == "AXWebArea" { context.inWebArea = true }
            if current == "AXToolbar" { context.inToolbar = true }
            if current == kAXWindowRole as String {
                var button: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXDefaultButtonAttribute as CFString, &button) == .success,
                   let button, CFGetTypeID(button) == AXUIElementGetTypeID() {
                    let target = activation(button as! AXUIElement, structure: .defaultButton)
                    if context.activation == nil || context.activation == .unknown || context.activation == .playback || context.activation == .draft ||
                        target == .purchase || target == .permanentDeletion {
                        context.activation = target
                    }
                }
                let title = string(element, kAXTitleAttribute) ?? ""
                if title.range(of: compose, options: [.regularExpression, .caseInsensitive]) != nil { context.inCompose = true }
                context.known = true
                break
            }
            if current == kAXApplicationRole as String {
                context.known = true
                break
            }
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value)
            // No parent at all: this is the top, so the whole way up was read.
            if result == .noValue || result == .attributeUnsupported {
                context.known = true
                break
            }
            guard result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { break }
            // The type was checked just above.
            element = value as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.05)
            role = string(element, kAXRoleAttribute)
        }
        if context.activation == .playback && (!context.known || context.inCompose || context.isSearch) {
            context.activation = .unknown
        }
        return context
    }

    /// The words that say what a field is for: its title, description, placeholder, identifiers,
    /// help, and the label drawn beside it.
    static func fieldWords(_ element: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(element, 0.05)
        var words = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute,
                     kAXHelpAttribute, "AXDOMIdentifier"].compactMap { string(element, $0) }
        var title: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleUIElementAttribute as CFString, &title) == .success,
           let title, CFGetTypeID(title) == AXUIElementGetTypeID() {
            // The type was checked just above.
            let label = title as! AXUIElement
            words += [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { string(label, $0) }
        }
        // Keep field attributes separate. Split semantic identifiers such as
        // loginOTPField before matching, without treating opaque IDs as prose.
        let separated = words.map {
            $0.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
              .replacingOccurrences(of: "([A-Z])([A-Z][a-z])", with: "$1 $2", options: .regularExpression)
        }
        return (words + separated).joined(separator: "\n")
    }

    /// Accessibility's coordinates (top left origin) to AppKit's global points.
    static func appKitPoint(fromAX point: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// A rectangle in Accessibility's coordinates (top left origin) in AppKit's global points.
    static func appKitRect(fromAX rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func focusedIsSecure() -> Bool {
        guard let focused = focusedElement() else { return false }
        return string(focused, kAXSubroleAttribute) == kAXSecureTextFieldSubrole as String
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// Whether the screen around a point differs from the picture the model saw: a fresh picture
    /// of a small square around it, compared with the same square of the old one.
    private func screenChanged(around point: CGPoint, seen: Sighting) async -> Bool {
        let half: CGFloat = 36
        let local = CGPoint(x: point.x - seen.frame.minX, y: seen.frame.maxY - point.y)
        let square = CGRect(x: local.x - half, y: local.y - half, width: half * 2, height: half * 2)
            .intersection(CGRect(origin: .zero, size: seen.frame.size))
        guard square.width > 8, square.height > 8 else { return true }
        let fresh = try? await ScreenEyes.picture(displayID: seen.displayID, rect: square,
                                                   pixelSize: CGSize(width: square.width * seen.scale, height: square.height * seen.scale))
        let old = seen.image.cropping(to: CGRect(x: square.minX * seen.scale, y: square.minY * seen.scale,
                                                 width: square.width * seen.scale, height: square.height * seen.scale))
        return Self.difference(old, fresh) > 16
    }

    /// Treat missing images or failed rendering as the maximum possible difference.
    static func difference(_ a: CGImage?, _ b: CGImage?) -> Double {
        func grey(_ image: CGImage) -> [UInt8]? {
            var pixels = [UInt8](repeating: 0, count: 24 * 24)
            let ok = pixels.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(data: buffer.baseAddress, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 24,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: 24, height: 24))
                return true
            }
            return ok ? pixels : nil
        }
        guard let a, let b, let one = grey(a), let two = grey(b) else { return 255 }
        let total = zip(one, two).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(total) / Double(one.count)
    }

    // MARK: - Settling, and telling whether the screen changed

    /// A picture in grey, shrunk to `width` pixels wide.
    private nonisolated static func grey(_ image: CGImage, width: Int) -> [UInt8] {
        let height = max(1, Int((Double(width) * Double(image.height) / Double(max(1, image.width))).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// How many pixels differ clearly between two pictures, compared in grey at `width` pixels wide.
    nonisolated static func changedPixels(_ a: CGImage, _ b: CGImage, width: Int) -> Int {
        let one = grey(a, width: width), two = grey(b, width: width)
        guard one.count == two.count else { return one.count }
        return zip(one, two).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) }
    }

    /// Whether the screen differs at all between two pictures of it. Compared finely (512 pixels
    /// wide), so a few typed letters count as a change: only a screen that truly stayed the same
    /// lets a step go without a new picture.
    static func screenDiffers(_ a: CGImage, _ b: CGImage) -> Bool {
        changedPixels(a, b, width: 512) > 0
    }

    /// Waits for the screen to settle after an action, instead of a fixed sleep: until two frames
    /// in a row show no change from the one before, at most 400 ms. Small pictures are enough to
    /// see whether anything still moves.
    nonisolated static func settle(after seen: Sighting) async {
        let deadline = Date().addingTimeInterval(0.4)
        let size = seen.frame.size
        guard size.width > 0, size.height > 0 else { return }
        let pixels = CGSize(width: 256, height: (256 * size.height / size.width).rounded())
        guard let frame = try? await ScreenEyes.prepareCapture(displayID: seen.displayID,
            rect: CGRect(origin: .zero, size: size), pixelSize: pixels) else { return }
        await settle(until: deadline, frame: frame)
    }

    nonisolated static func settle(until deadline: Date, frame: () async throws -> CGImage) async {
        guard !Task.isCancelled, Date() < deadline, var last = try? await frame() else { return }
        var quiet = 0
        while quiet < 2, Date() < deadline, !Task.isCancelled {
            guard let next = try? await frame(), !Task.isCancelled else { return }
            quiet = changedPixels(last, next, width: 256) > 2 ? 0 : quiet + 1
            last = next
        }
    }

    // MARK: - Marks: the front window's controls as text

    /// One control of the front window, for a model that aims better from text than from a picture.
    struct Mark: Sendable, Equatable {
        /// What it is ("button", "text field").
        let role: String
        /// Its label, at most 40 characters.
        let label: String
        /// Its centre, in pixels of the screenshot.
        let center: CGPoint
        var identity: ControlIdentity?
        var area: ControlArea = .unknown
        var focused: Bool = false
        var placeholder: String = ""
        var structure: ConsequenceGate.Structure = .unspecified

        /// A candidate only. The executor resolves the actual AX hit afresh.
        var navigates: Bool {
            guard let axRole = Element.navigationRoles.first(where: { $0.value == role })?.key else { return false }
            return ConsequenceGate.target(role: axRole, label: label, structure: structure).opensView
        }
    }

    /// Up to `limit` controls of the front window (buttons, links, fields, checkboxes, menus),
    /// read with Accessibility in one walk of at most 600 elements and 150 ms, so a slow app
    /// cannot hold Wingsuit up. Empty when Wingsuit may not read other apps or is in front itself.
    static func marks(in seen: Sighting, limit: Int = 40) -> [Mark] {
        guard ControlAccess.isAllowed, let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(), seen.stillTargets(app.processIdentifier),
              limit > 0 else { return [] }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.05)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return [] }
        let roles = Element.markRoles
        let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                          kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
                          kAXSubroleAttribute, kAXFocusedAttribute, kAXEnabledAttribute, "AXHidden",
                          kAXURLAttribute, kAXTabsAttribute] as CFArray
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let deadline = Date().addingTimeInterval(0.15)
        // The type was checked just above.
        var queue: [(AXUIElement, ControlArea, Bool)] = [(window as! AXUIElement, .unknown, false)]
        var visited = 0
        var marks: [Mark] = []
        // A row of recommendations can contain all 40 early buttons. Keep the
        // time and node budgets, but choose what to send after seeing the fields.
        while visited < queue.count, visited < 600, Date() < deadline, !Task.isCancelled {
            let (element, parent, isTab) = queue[visited]
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.05)
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
                  let values = raw as? [AnyObject], values.count == 14,
                  (values[11] as? Bool) != true else { continue }
            let role = values[0] as? String ?? ""
            let subrole = values[8] as? String ?? ""
            let area = ControlArea.resolve(role: role, subrole: subrole, parent: parent)
            if let children = values[7] as? [AXUIElement], queue.count < 600 {
                let tabs = role == "AXTabGroup" ? values[13] as? [AXUIElement] : nil
                queue += children.prefix(600 - queue.count).map { child in
                    (child, area, tabs?.prefix(100).contains(where: { CFEqual($0, child) }) == true)
                }
            }
            guard let name = roles[role], subrole != "AXSecureTextField",
                  (values[10] as? Bool) != false else { continue }
            var position = CGPoint.zero, size = CGSize.zero
            guard CFGetTypeID(values[5]) == AXValueGetTypeID(), CFGetTypeID(values[6]) == AXValueGetTypeID(),
                  // The types were checked just above.
                  AXValueGetValue(values[5] as! AXValue, .cgPoint, &position),
                  AXValueGetValue(values[6] as! AXValue, .cgSize, &size),
                  size.width > 1, size.height > 1 else { continue }
            let isField = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role)
            // An entered value can be a secret or an entire draft, never a field name.
            let names = isField ? [values[1], values[2], values[4]] : [values[1], values[2], values[3], values[4]]
            let label = names.lazy.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
            guard !label.isEmpty || isField else { continue }
            let centre = CGPoint(x: position.x + size.width / 2, y: primaryHeight - (position.y + size.height / 2))
            let pixel = CGPoint(x: ((centre.x - seen.frame.minX) * seen.scale).rounded(), y: ((seen.frame.maxY - centre.y) * seen.scale).rounded())
            guard seen.contains(pixel) else { continue }
            let isSearch = isField && (role == "AXSearchField" || subrole == "AXSearchField")
            let hint = isField ? (values[4] as? String ?? "") : ""
            let scheme = (values[12] as? URL)?.scheme
            let link = role == "AXLink" && (scheme == "https" || scheme == "http")
            marks.append(Mark(role: isSearch ? "search field" : name, label: String(label.replacingOccurrences(of: "\n", with: " ").prefix(40)),
                              center: pixel, identity: ControlIdentity(element), area: area,
                              focused: values[9] as? Bool ?? false, placeholder: String(hint.prefix(64)),
                              structure: isTab ? .tab : link ? .webLink : .unspecified))
        }
        guard app.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return [] }
        return ranked(marks, limit: limit)
    }
}

/// Waits for one of a few signals (notifications, a new window in an app) or a deadline, and
/// then takes its observers away again. Used where a fixed sleep used to be.
@MainActor
private final class Waiter {
    let ready: @MainActor () -> Bool
    var continuation: CheckedContinuation<Void, Never>?
    var tokens: [NSObjectProtocol] = []
    var tokensCenter: NotificationCenter?
    /// Ends the wait at its deadline; cancelled when something else ends it first.
    var deadline: Task<Void, Never>?
    /// Checks again every `Tuning.appWaitPoll` seconds; cancelled when the wait ends.
    var poll: Task<Void, Never>?
    private var observer: AXObserver?

    init(ready: @escaping @MainActor () -> Bool) {
        self.ready = ready
    }

    func check() {
        if ready() { finish() }
    }

    /// Listens for Accessibility's "window created" in a process.
    func watchWindows(of pid: pid_t) {
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            // The observer's run loop source is on the main run loop, so this runs on the main thread.
            let waiter = Unmanaged<Waiter>.fromOpaque(refcon).takeUnretainedValue()
            // A new window may still be on its way to the screen: the poll sees it arrive.
            MainActor.assumeIsolated { waiter.check() }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let application = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(created, application, kAXWindowCreatedNotification as CFString, refcon) == .success else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
    }

    /// Ends the wait, once, and removes every observer.
    func finish() {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.cancel()
        deadline = nil
        poll?.cancel()
        poll = nil
        for token in tokens { tokensCenter?.removeObserver(token) }
        tokens = []
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            self.observer = nil
        }
        continuation.resume()
    }
}

/// Text and fields Wingsuit never types into: card numbers, identity numbers, and fields for
/// passwords, one-time codes, card details or passports. The owner types those themselves.
enum Secrets {
    /// What kind of secret the text looks like, or nil.
    static func kind(in text: String) -> String? {
        if hasCardNumber(text) { return "a card number" }
        if hasSocialSecurityNumber(text) { return "a Social Security number" }
        return nil
    }

    /// Whether the text holds 13 to 19 digits that pass the Luhn check, written as a card number
    /// is: groups of digits with spaces, dashes or dots between them. Other digits may follow or
    /// come before it (a CVV, an expiry date), so every stretch of whole groups of card length is
    /// tested, not only the whole run; and in an unbroken run longer than a card, its card-length
    /// start and end.
    static func hasCardNumber(_ text: String) -> Bool {
        for run in matches(of: "(?<!\\d)\\d+(?:[ .\\-\\u00A0]{1,3}\\d+)*", in: text) {
            let groups = run.split { !$0.isNumber }.map(String.init)
            for start in groups.indices {
                var digits = ""
                for group in groups[start...] {
                    digits += group
                    if digits.count > 19 { break }
                    if digits.count >= 13, luhn(digits) { return true }
                }
            }
            for group in groups where group.count > 19 {
                for length in 13...19 where luhn(String(group.prefix(length))) || luhn(String(group.suffix(length))) {
                    return true
                }
            }
        }
        return false
    }

    /// Whether the text holds a Social Security number: three, two and four digits with the same
    /// dash or space between both pairs, or nine digits standing alone. A ZIP+4 code (five, a
    /// dash, four) does not fit, and numbers no SSN can have (area 000, 666 or 900 and above,
    /// group 00, serial 0000) are left alone.
    static func hasSocialSecurityNumber(_ text: String) -> Bool {
        matches(of: "(?<!\\d)(?:\\d{3}([- ])\\d{2}\\1\\d{4}|\\d{9})(?![\\d-])", in: text).contains { match in
            let digits = match.filter(\.isNumber)
            guard digits.count == 9 else { return false }
            let area = digits.prefix(3), group = digits.dropFirst(3).prefix(2), serial = digits.suffix(4)
            return area != "000" && area != "666" && !area.hasPrefix("9") && group != "00" && serial != "0000"
        }
    }

    /// What a field is for, from the words that describe it, when it is for a secret; else nil.
    static func field(_ words: String) -> String? {
        let kinds: [(pattern: String, kind: String)] = [
            ("pass ?word|passwd|passcode|pass ?key|\\bpin\\b", "a password or passcode"),
            ("(?<![a-z0-9])(?:one[-_ ]?time[-_ ]?(?:code|password|passcode|pin|token)|otp|verification[-_ ]?code|security[-_ ]?code|2fa|two[-_ ]?factor)(?![a-z0-9])", "a one-time code"),
            ("\\bcvv|\\bcvc|\\bcsc\\b|card ?number|credit ?card|debit ?card|cc-?number|cardnumber", "card details"),
            ("\\bssn\\b|social security", "a Social Security number"),
            ("passport", "a passport number"),
        ]
        return kinds.first { words.range(of: $0.pattern, options: [.regularExpression, .caseInsensitive]) != nil }?.kind
    }

    /// The Luhn checksum, for 13 to 19 digits.
    static func luhn(_ digits: String) -> Bool {
        let values = digits.compactMap(\.wholeNumberValue)
        guard (13...19).contains(values.count), values.count == digits.count else { return false }
        var sum = 0
        for (index, value) in values.reversed().enumerated() {
            if index % 2 == 1 {
                let doubled = value * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += value
            }
        }
        return sum % 10 == 0
    }

    private static func matches(of pattern: String, in text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
}
