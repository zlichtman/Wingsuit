import CoreGraphics
import WingsuitKernel

/// The kinds of the owner's own input that hold the task back, each with its own cooldown
/// (`Tuning`): brushing the mouse is not typing a sentence.
enum OwnerInput: CaseIterable, Sendable {
    case pointer, scroll, click, keys

    /// How long after the owner's last input of this kind the next action waits.
    var cooldown: Double {
        switch self {
        case .pointer: Tuning.ownerPointerCooldown
        case .scroll: Tuning.ownerScrollCooldown
        case .click: Tuning.ownerClickCooldown
        case .keys: Tuning.ownerKeysCooldown
        }
    }

    /// How every pause line begins. The wings read it (`WingMood.isAction`): a pause is
    /// Wingsuit holding back, never an action of its own.
    static let pausePrefix = "Paused while you"

    /// What the bar says while this kind holds the task: "Paused while you type…".
    var status: String {
        let what = switch self {
        case .pointer: "move the pointer"
        case .scroll: "scroll"
        case .click: "click"
        case .keys: "type"
        }
        return "\(Self.pausePrefix) \(what)\u{2026}"
    }

    /// Whether this kind can change what is on screen. Moving the pointer alone does not, so a
    /// picture taken before it is still good.
    var changesScreen: Bool { self != .pointer }
}

/// The owner's input while a task runs: when each kind last came, and what they did since the
/// model's last picture, to tell it with the next one. Wingsuit's own events never reach this:
/// the task runner leaves out `Executor.isOwn` events, and anything but the hardware's own in
/// the moment after one of Wingsuit's, before recording.
struct OwnerActivity {
    /// One thing the owner did, for the model's next results.
    struct Event: Equatable {
        let kind: OwnerInput
        /// Where, in AppKit's global points, for clicks and scrolls.
        let point: CGPoint?
    }

    private(set) var last: [OwnerInput: Moment] = [:]
    /// What the owner did since the model's last picture, oldest first, at most 20.
    private(set) var since: [Event] = []
    /// The owner moved the pointer while Wingsuit was using it, since the last picture.
    private(set) var tookPointer = false

    mutating func record(_ kind: OwnerInput, at moment: Moment, point: CGPoint? = nil) {
        last[kind] = moment
        // Pointer movement on its own is not reported: it changes nothing on screen.
        guard kind != .pointer else { return }
        // Typing is one entry however many keys, and one scroll gesture (dozens of wheel
        // events) is one scroll, where it ended.
        if kind == .keys, since.contains(where: { $0.kind == .keys }) { return }
        if kind == .scroll, since.last?.kind == .scroll {
            since[since.count - 1] = Event(kind: kind, point: point)
            return
        }
        if since.count < 20 { since.append(Event(kind: kind, point: point)) }
    }

    /// The owner's pointer was not where Wingsuit's own event left it: the next pointer action
    /// waits, and the model is told.
    mutating func pointerTaken(at moment: Moment) {
        last[.pointer] = moment
        tookPointer = true
    }

    /// The input still holding an action back, and how many seconds are left: the kind with the
    /// most time left. Pointer movement counts only for an action that uses the pointer, since
    /// only then would Wingsuit's event land while the owner's hand is on the mouse.
    func holding(pointerAction: Bool, at now: Moment) -> (kind: OwnerInput, left: Double)? {
        var found: (kind: OwnerInput, left: Double)?
        for kind in OwnerInput.allCases where kind != .pointer || pointerAction {
            guard let at = last[kind] else { continue }
            let left = kind.cooldown - (now - at).seconds
            if left > 0, left > (found?.left ?? 0) { found = (kind, left) }
        }
        return found
    }

    /// When the owner last did something that can change the screen (a click, a scroll, a key):
    /// a picture taken before it may be out of date.
    var lastChange: Moment? {
        OwnerInput.allCases.filter(\.changesScreen).compactMap { last[$0] }.max()
    }

    /// Takes what the owner did since the last picture, as lines for the model, and starts
    /// again. `pixel` turns a global point into the new picture's pixels (nil off it).
    mutating func drain(pixel: (CGPoint) -> CGPoint?) -> [String] {
        let lines = Self.lines(since, tookPointer: tookPointer, pixel: pixel)
        since = []
        tookPointer = false
        return lines
    }

    /// "Since your last picture the owner clicked at (812, 440) and pressed keys (points in this
    /// picture's pixels).", and a line when they took the pointer from Wingsuit.
    static func lines(_ events: [Event], tookPointer: Bool, pixel: (CGPoint) -> CGPoint?) -> [String] {
        var pictured = false
        /// " at (812, 440)", " on another display", or nothing when where is not known; nil when
        /// the owner did not do it.
        func places(_ kind: OwnerInput) -> String? {
            let points = events.filter { $0.kind == kind }.map(\.point)
            guard !points.isEmpty else { return nil }
            let known = points.compactMap { $0 }
            guard !known.isEmpty else { return "" }
            let pixels = known.compactMap(pixel)
            guard !pixels.isEmpty else { return " on another display" }
            pictured = true
            let shown = pixels.prefix(3).map { "(\(Int($0.x)), \(Int($0.y)))" }
            var text = " at " + shown.joined(separator: ", ")
            if points.count > shown.count { text += " and \(points.count - shown.count) more time(s)" }
            return text
        }
        var deeds: [String] = []
        if let at = places(.click) { deeds.append("clicked" + at) }
        if let at = places(.scroll) { deeds.append("scrolled" + at) }
        if events.contains(where: { $0.kind == .keys }) { deeds.append("pressed keys") }
        var lines: [String] = []
        if !deeds.isEmpty {
            let list = deeds.count == 1 ? deeds[0] : deeds.dropLast().joined(separator: ", ") + " and " + deeds[deeds.count - 1]
            lines.append("Since your last picture the owner \(list)\(pictured ? " (points in this picture's pixels)" : "").")
        }
        if tookPointer { lines.append("The owner moved the pointer while Wingsuit was using it; it stays where they put it.") }
        return lines
    }
}
