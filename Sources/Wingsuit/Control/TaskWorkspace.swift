import AppKit
import ApplicationServices
import WingsuitKernel

/// Ephemeral evidence for tidying a completed task. No titles, URLs, text,
/// screen contents or window references go to a model or persist across tasks.
@MainActor
final class TaskWorkspace {
    typealias ID = Executor.ControlIdentity
    static var enabled: Bool { UserDefaults.standard.object(forKey: "closeTaskWindows") as? Bool ?? true }

    /// Canonicalize the model's shortcut only to identify its proposal.
    /// Ownership always requires a real before/after observation.
    static func chord(_ keys: String?) -> String {
        let parts = (keys ?? "").lowercased().split(separator: "+").map {
            let part = $0.trimmingCharacters(in: .whitespaces)
            switch part {
            case "command": return "cmd"
            case "opt", "alt": return "option"
            default: return part
            }
        }
        guard let last = parts.last else { return "" }
        return (parts.dropLast().sorted() + [last]).joined(separator: "+")
    }

    /// A proposal to tidy the workspace can narrow a close to one item.
    /// Never turn a click, a different chord or a commitment into a close.
    static func requestsClose(_ tool: String, _ args: ActionArguments) -> Bool {
        tool == "press_keys" && args.intent == "restore_workspace" && args.requested_command == nil &&
            (args.effect == nil || args.effect == "navigation") && ["cmd+w", "cmd+shift+w"].contains(chord(args.keys))
    }

    /// An answer or a delivered note can stand on its own. Arriving at a
    /// destination, playing media or editing a draft cannot. A plain reply
    /// after a verified lookup can omit the done tool entirely.
    static func shouldRestore(workspace: String?, result: String?, note: Bool, answer: String, lookup: Bool) -> Bool {
        guard workspace != "keep", result != "incomplete", result != "field_edit", result != "navigation" else { return false }
        if workspace == "finished" { return true }
        guard workspace == nil, result == nil || result == "answer" || (result == "visual" && note) else { return false }
        return note || ((result == "answer" || lookup) && !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    enum Receipt: String {
        case hidden = "Hid the app opened for this task."
        case restored = "The original workspace was already restored."
        case tab = "Closed the temporary tab."
        case window = "Closed the temporary window."
        case kept = "Kept the workspace open for the result."
        case edited = "Left a possible draft or edit open."
        case input = "Left the workspace open after your input."
        case unverified = "I couldn’t verify safe cleanup of all temporary items."
    }

    enum Kind: String {
        case app, window, tab
        var character: String { self == .app ? "h" : "w" }
        func title(app: String) -> String {
            switch self {
            case .app: "hide " + app.lowercased()
            case .window: "close window"
            case .tab: "close tab"
            }
        }
    }

    struct Tabs: Equatable {
        let members: [ID]
        let selected: ID?
    }

    struct View {
        let pid: pid_t
        let launched: Date
        var windows: [ID]
        var window: ID
        /// nil means the tab strip could not be read unambiguously.
        var tabs: Tabs?
        var edited: Bool?
        var browsing: Bool
        var composing: Bool
        var frame: CGRect
        var toolbarField: ID?
        var searchField: ID?

        func queryField(intent: String?, address: ID?) -> ID? {
            guard !composing else { return nil }
            if let searchField { return searchField }
            guard intent == "enter_query", address == toolbarField else { return nil }
            return toolbarField
        }

        func sameTarget(as other: Self) -> Bool {
            pid == other.pid && launched == other.launched && window == other.window &&
            windows == other.windows && tabs == other.tabs
        }
    }

    struct Item {
        let kind: Kind
        let prior: View?
        let opened: View
        var written = false
        var lookup = false

        func menuTitles(app: String) -> Set<String> {
            var titles: Set<String> = [kind.title(app: app)]
            if kind == .window, let tabs = opened.tabs, let selected = tabs.selected, tabs.members == [selected] {
                titles.insert(Kind.tab.title(app: app))
            }
            return titles
        }

        func canRestore(_ view: View) -> Bool {
            guard !written, view.sameTarget(as: opened), !view.composing, view.edited != true else { return false }
            // A new process might have restored documents. Only hide it, never quit.
            if kind == .app { return true }
            // A new editor or an unknown modification flag is not a disposable page.
            return view.edited == false && view.browsing
        }
    }

    /// The currently active window is sampled at task start. Other applications
    /// get their first baseline when they first become active, before changing
    /// anything in them. A fresh delta is also required around the exact action.
    struct Ledger {
        let running: Set<pid_t>
        private var first: [View] = []
        private(set) var items: [Item] = []

        init(running: Set<pid_t>, initial: View?) {
            self.running = running
            if let initial { first.append(initial) }
        }

        /// A hint for planning only. Cleanup rechecks the actual front window,
        /// selected tab, menu, input and edit state just before posting a key.
        func guidance(front pid: pid_t) -> String {
            guard let item = items.last, item.opened.pid == pid else {
                return "No verified temporary item in front. For a new web lookup, first open a new tab with cmd+t. Do not close an existing tab or window."
            }
            if item.written { return Receipt.edited.rawValue }
            if item.kind == .app {
                return "Wingsuit launched this app. restore_workspace can hide it only. Open a new tab for a temporary web lookup."
            }
            return "Wingsuit tracked a new \(item.kind.rawValue). Propose restore_workspace only if that item is still in front."
        }

        mutating func protect(_ view: View?) {
            for i in items.indices {
                let item = items[i]
                if let view {
                    guard item.opened.window == view.window else { continue }
                    if item.kind == .tab, let selected = view.tabs?.selected,
                       selected != item.opened.tabs?.selected { continue }
                }
                items[i].written = true
            }
        }

        mutating func remember(_ view: View) {
            if !first.contains(where: { $0.pid == view.pid && $0.window == view.window }) {
                first.append(view)
            }
        }

        /// A key, click or scroll can take ownership of any older surface.
        /// Preserve the baseline so those surfaces can never be re-acquired.
        mutating func ownerTookOver() {
            first.append(contentsOf: items.map(\.opened))
            items.removeAll()
        }

        mutating func retireLast() {
            if let item = items.popLast() { first.append(item.opened) }
        }

        mutating func searched(_ view: View) {
            guard let i = items.lastIndex(where: { $0.opened.sameTarget(as: view) }) else { return }
            items[i].lookup = true
        }

        mutating func record(_ kind: Kind, prior: View?, runningBefore: Set<pid_t>,
                             at start: Date, current: View) {
            if let prior { remember(prior) }
            defer { remember(current) }
            guard !current.composing, current.edited != true, current.windows.contains(current.window) else { return }
            if kind == .app {
                guard !running.contains(current.pid), !runningBefore.contains(current.pid),
                      current.launched >= start, current.windows == [current.window] else { return }
            } else {
                guard let prior, current.pid == prior.pid, current.launched == prior.launched,
                      let tabs = current.tabs else { return }
                // A new window can be an existing tab detached from its owner.
                // A moved tab is never a new task surface.
                if let selected = tabs.selected,
                   prior.tabs?.members.contains(selected) == true ||
                   first.contains(where: { $0.pid == current.pid && $0.tabs?.members.contains(selected) == true }) {
                    return
                }
                if kind == .window {
                    guard !first.contains(where: { $0.pid == current.pid && $0.windows.contains(current.window) }),
                          current.windows.filter({ $0 != current.window }) == prior.windows,
                          current.windows.count == prior.windows.count + 1,
                          tabs.members.isEmpty || (tabs.members.count == 1 && tabs.members.first == tabs.selected) else { return }
                } else {
                    guard current.window == prior.window, current.windows == prior.windows,
                          let previous = prior.tabs, previous.selected != nil, let new = tabs.selected,
                          first.first(where: { $0.window == prior.window })?.tabs != nil,
                          tabs.members.count == previous.members.count + 1,
                          tabs.members.filter({ $0 != new }) == previous.members else { return }
                }
            }
            guard !items.contains(where: { $0.kind == kind && $0.opened.sameTarget(as: current) }) else { return }
            items.append(Item(kind: kind, prior: prior, opened: current))
        }
    }

    private struct Before {
        let id: String
        let kind: Kind?
        let prior: View?
        let running: Set<pid_t>
        let at: Date
    }
    private var began: Moment?
    private var ledger: Ledger?
    private var pending: Before?
    private var address: ID?
    var hasOwnedItems: Bool { ledger?.items.isEmpty == false }
    var verifiedLookup: Bool { ledger?.items.last?.lookup == true }

    func guidance(for seen: Sighting) -> String? {
        guard let pid = seen.capturedFrontPID ?? seen.observedAppPID else { return nil }
        return ledger?.guidance(front: pid)
    }

    private static var processes: Set<pid_t> {
        Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
    }

    func begin() {
        began = .now
        pending = nil
        address = nil
        ledger = Ledger(running: Self.processes, initial: Self.front())
    }

    private func active(_ executor: Executor) -> Bool {
        guard let began else { return false }
        return !Task.isCancelled && !executor.dryRun && !executor.redirected() && executor.controlMode().controlsMac
            && !(executor.ownerActiveAt().map { $0 > began } ?? false)
    }

    func before(_ action: ToolCall, executor: Executor) {
        pending = nil
        if let start = began, let input = executor.ownerActiveAt(), input > start {
            ledger?.ownerTookOver()
            address = nil
            began = input
        }
        guard active(executor), !["wait", "scroll"].contains(action.name) else { return }
        let focusedAddress = address
        address = nil
        var kind: Kind?
        var edit = false
        switch action.name {
        case "open_app": kind = .app
        case "click": break // Bind to the actual button only after a verified click.
        case "press_keys":
            switch Self.chord(TaskProgress.arguments(for: action)?.keys) {
            case "cmd+t": kind = .tab
            case "cmd+n", "cmd+shift+n": kind = .window
            case "cmd+shift+w", "cmd+option+w": return // Blocked by the gate. No edit took place.
            case "cmd+l":
                guard hasOwnedItems else { return }
                address = focusedAddress
            case "cmd+a": address = focusedAddress; return
            case "cmd+f", "return", "enter", "tab", "escape", "up", "down", "left", "right": return
            default: edit = true
            }
        case "type_text":
            guard hasOwnedItems else { return }
            let view = Self.front()
            guard let view, view.queryField(intent: TaskProgress.arguments(for: action)?.intent, address: focusedAddress) != nil else {
                ledger?.protect(view)
                return
            }
            pending = Before(id: action.id, kind: nil, prior: view, running: [], at: Date())
            return
        case "drag": edit = true
        case "use_app": edit = TaskProgress.arguments(for: action)?.steps?.isEmpty == false
        default: return
        }
        if edit {
            if hasOwnedItems { ledger?.protect(Self.front()) }
            return
        }
        let prior = kind == .app ? nil : Self.front()
        if let prior { ledger?.remember(prior) }
        pending = Before(id: action.id, kind: kind, prior: prior,
                         running: kind == .app ? Self.processes : [], at: Date())
    }

    /// Called after the next observation, never from a proposed tool or preview.
    func after(_ action: ToolCall, result: String, executor: Executor) {
        defer { pending = nil }
        guard let pending, pending.id == action.id else { return }
        if action.name == "type_text" {
            guard active(executor), executor.interruption == nil, let prior = pending.prior,
                  let target = executor.lastWriteTarget, ID(target) == (prior.searchField ?? prior.toolbarField),
                  result.hasPrefix("Verified:") else {
                ledger?.protect(nil)
                return
            }
            ledger?.searched(prior)
            return
        }
        guard active(executor), executor.interruption == nil else { return }
        let kind: Kind
        switch action.name {
        case "open_app":
            guard pending.kind == .app, result.hasPrefix("Clicked "), executor.lastNavigationPID != nil else { return }
            kind = .app
        case "press_keys":
            guard result.hasPrefix("Pressed ") else { return }
            guard let requested = pending.kind else {
                // Only ⌘L on a web page may arm an existing toolbar field.
                if let prior = pending.prior, prior.browsing, let now = Self.front(),
                   prior.sameTarget(as: now), now.toolbarField != prior.toolbarField {
                    address = now.toolbarField
                }
                return
            }
            kind = requested
        case "click":
            guard result.hasPrefix("Clicked "), executor.lastNavigationPID == pending.prior?.pid else { return }
            if executor.followedWebLink, let prior = pending.prior, prior.browsing,
               let current = Self.front(), current.browsing, active(executor) {
                ledger?.record(current.window == prior.window ? .tab : .window,
                               prior: prior, runningBefore: [], at: pending.at, current: current)
                return
            }
            switch executor.lastNavigationLabel?.lowercased() {
            case "new tab": kind = .tab
            case "new window": kind = .window
            default: return
            }
        default: return
        }
        guard let current = Self.front(), active(executor),
              kind != .app || executor.lastNavigationPID == current.pid else { return }
        let count = ledger?.items.count
        ledger?.record(kind, prior: pending.prior, runningBefore: pending.running, at: pending.at, current: current)
        if ledger?.items.count != count, pending.prior?.browsing == true {
            address = current.toolbarField
        }
    }

    /// The constructor is private to this file. The executor rechecks this
    /// short-lived proof both before entering its key path and at the final post.
    struct Cleanup {
        fileprivate let item: Item
        fileprivate let menu: AskBefore.MenuShortcut
        fileprivate let began: Moment
        var keys: String { "cmd+" + item.kind.character }
        var pid: pid_t { item.opened.pid }

        @MainActor func current(in seen: Sighting, executor: Executor) -> Bool {
            guard TaskWorkspace.enabled, ScreenEyes.frontAppOnly == (seen.capturedFrontPID != nil),
                  seen.stillTargets(pid), let key = Executor.keyCodes[item.kind.character],
                  let front = TaskWorkspace.front(), item.canRestore(front), front.frame.intersects(seen.frame),
                  menu.current(key: key), ID(menu.window) == front.window,
                  !(executor.ownerActiveAt().map { $0 > began } ?? false) else { return false }
            return true
        }
    }

    /// Reverse order only. Never launch, switch back to a background app,
    /// dismiss a prompt, retry a close, or claim success from a key receipt.
    func cleanup(executor: Executor, singleClose: Bool = false, observe: () async throws -> Sighting) async -> [Receipt] {
        guard let began, let items = ledger?.items, !items.isEmpty else { return [] }
        defer {
            pending = nil
            address = nil
            if !singleClose { ledger = nil; self.began = nil }
        }
        var receipts: [Receipt] = []
        func stopped() -> [Receipt] {
            let owner = executor.ownerActiveAt().map { $0 > began } ?? false
            return receipts + [owner ? .input : .unverified]
        }
        for item in items.suffix(singleClose ? 1 : items.count).reversed() {
            let pid = item.opened.pid
            guard active(executor), let seen = try? await observe(), active(executor),
                  seen.stillTargets(pid), let view = Self.front() else { return stopped() }
            // The task may already have closed the newest child. Matching
            // the complete previous view means no keystroke is needed.
            if item.prior?.sameTarget(as: view) == true {
                if singleClose {
                    ledger?.retireLast()
                    return [.restored]
                }
                continue
            }
            if item.written || view.composing || view.edited == true {
                receipts.append(.edited)
                return receipts
            }
            guard item.canRestore(view),
                  view.frame.intersects(seen.frame), let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier == pid, let name = app.localizedName, !name.isEmpty,
                  let key = Executor.keyCodes[item.kind.character],
                  let menu = AskBefore.menuShortcut(pid: pid, key: key, character: item.kind.character,
                                                    titles: item.menuTitles(app: name), allowWindowFocus: true),
                  active(executor) else { return stopped() }
            let command = Cleanup(item: item, menu: menu, began: began)
            // A posted chord without readback must never be retried. Keep
            // earlier verified items available for the next observation.
            if singleClose { ledger?.retireLast() }
            guard await executor.restoreWorkspace(command, seen: seen) else { return stopped() }
            let changed = await Executor.waitFor(until: Date().addingTimeInterval(0.6)) {
                guard self.active(executor) else { return true }
                if item.kind == .app {
                    return app.isHidden && !app.isTerminated && app.launchDate == item.opened.launched
                }
                guard let previous = item.prior, let now = Self.front() else { return false }
                return previous.sameTarget(as: now)
            }
            guard active(executor), changed else { return stopped() }
            receipts.append(item.kind == .app ? .hidden : item.kind == .tab ? .tab : .window)
        }
        return receipts
    }
}

private extension TaskWorkspace {
    /// Read the foreground window only. Do not traverse documents or web
    /// content looking for things that look like tabs.
    static func front() -> View? {
        let deadline = Moment.now + .milliseconds(120)
        guard !Task.isCancelled, let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier, app.processIdentifier != getpid(),
              !Executor.isOwnersAlone(bundle), ControlAccess.allows(bundle), let launched = app.launchDate,
              let focus = Executor.focusedElement(), let window = AskBefore.standardWindow(pid: app.processIdentifier, focus: focus, allowWindowFocus: true),
              AskBefore.attribute(window, kAXModalAttribute) as? Bool == false,
              CFEqual(focus, window) || AskBefore.related(focus, kAXTopLevelUIElementAttribute).map({ CFEqual($0, window) }) == true,
              let frame = Executor.frame(window), !frame.isEmpty, Moment.now < deadline else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard let windows = AskBefore.attribute(application, kAXWindowsAttribute) as? [AXUIElement],
              windows.count <= 48, windows.contains(where: { CFEqual($0, window) }) else { return nil }
        let edited = AskBefore.attribute(window, kAXEditedAttribute) as? Bool
        let document = AskBefore.attribute(window, kAXDocumentAttribute)
        let scheme = ((document as? URL) ?? (document as? String).flatMap { URL(string: $0) })?.scheme?.lowercased()
        let context = Executor.focusContext()
        guard context.known, let active = Executor.focusedElement(), CFEqual(focus, active), Moment.now < deadline else { return nil }
        let field = context.inToolbar && !context.inWebArea && ["AXTextField", "AXComboBox"].contains(context.role ?? "")
        let tabs = tabStrip(window: window, deadline: deadline)
        guard Moment.now < deadline, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let current = AskBefore.related(application, kAXFocusedWindowAttribute), CFEqual(current, window)
        else { return nil }
        return View(pid: app.processIdentifier, launched: launched, windows: windows.map(ID.init),
                    window: ID(window), tabs: tabs, edited: edited, browsing: scheme == "https" || scheme == "http",
                    composing: context.inCompose, frame: Executor.appKitRect(fromAX: frame),
                    toolbarField: field ? ID(focus) : nil, searchField: context.isSearch ? ID(focus) : nil)
    }

    static func tabStrip(window: AXUIElement, deadline: Moment) -> Tabs? {
        var group: AXUIElement?
        var level = [window]
        var budget = 72
        for _ in 0..<4 {
            var next: [AXUIElement] = []
            for container in level {
                guard Moment.now < deadline, !Task.isCancelled,
                      let children = AskBefore.attribute(container, kAXChildrenAttribute) as? [AXUIElement],
                      children.count <= budget else { return nil }
                budget -= children.count
                for child in children {
                    guard Moment.now < deadline, let role = AskBefore.attribute(child, kAXRoleAttribute) as? String else { return nil }
                    switch role {
                    case "AXSheet", "AXDialog", "AXPopover": return nil
                    case "AXTabGroup":
                        guard group == nil else { return nil }
                        group = child
                    case "AXGroup", "AXToolbar": next.append(child)
                    default: break
                    }
                }
            }
            level = next
        }
        guard let group else { return level.isEmpty ? Tabs(members: [], selected: nil) : nil }
        guard let tabs = AskBefore.attribute(group, kAXTabsAttribute) as? [AXUIElement],
              !tabs.isEmpty, tabs.count <= 48 else { return nil }
        var members: [ID] = []
        var selected: ID?
        for tab in tabs {
            guard Moment.now < deadline, !members.contains(ID(tab)),
                  let host = AskBefore.related(tab, kAXWindowAttribute), CFEqual(host, window),
                  let active = (AskBefore.attribute(tab, kAXSelectedAttribute) as? Bool)
                      ?? (AskBefore.attribute(tab, kAXValueAttribute) as? Bool) else { return nil }
            members.append(ID(tab))
            if active {
                guard selected == nil else { return nil }
                selected = ID(tab)
            }
        }
        guard selected != nil else { return nil }
        return Tabs(members: members, selected: selected)
    }
}
