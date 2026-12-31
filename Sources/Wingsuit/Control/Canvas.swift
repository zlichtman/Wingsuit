import AppKit
import SwiftUI
import WebKit

/// Everything the model writes and draws on the screen, its answers included: the one note
/// system. There is one kind of note (`NoteBox`): a fitted surface with rounded corners, compact
/// padding and contrasting text, which a request can colour. The model's answer is
/// one of these notes (`say`), written beside the work as it streams in; the notes it shows with
/// `show` are the same notes. Marks (an arrow, a box, a circle, a highlight) point at things;
/// drawings (a chart, or offline HTML and CSS in whatever style the owner asks for, a team's
/// colours, a theme) are for anything more. Nothing in a drawing can run code or reach the
/// network: scripts are off and every load except inline data is blocked.
///
/// Everything shown gets the same X (`NoteMark`). A click closes it, a drag carries it.
/// Clicks pass through the rest except for scrollable notes and their reader controls. Every item
/// keeps to a size limit and one type scale, stays on the screen, and is moved clear of Wingsuit's
/// bar and the space under it where its questions appear rather than refused. Showing something
/// again where a thing of the same kind already is replaces it. While the owner is asked
/// something every item is hidden, so a drawing can never pose as the question; while Wingsuit
/// acts, nothing takes a click, and an item under the action is off the screen until it is over.
@MainActor
final class Canvas {
    /// What an item is, for its size limits and for what may replace it.
    enum Shape: Equatable {
        /// Words for the owner: a note or a label. Sized to its words.
        case note
        /// A chart or custom HTML: kept within `Tuning.drawingLargest`. Its words keep their size;
        /// asked for larger, its content flows into the smaller box (a chart's SVG scales).
        case drawing
        /// An arrow, box, circle or highlight over something on screen: drawn where it points,
        /// at any size the screen allows.
        case mark

        init(kind: String?) {
            switch kind {
            case "note", "label": self = .note
            case "arrow", "box", "highlight", "circle": self = .mark
            default: self = .drawing
            }
        }
    }

    @MainActor
    private final class Item {
        var name: String
        let page: NSPanel
        let mark: OverlayPanel
        let shape: Shape
        let tools: NoteTools?
        /// A note too long for its box scrolls, and takes the pointer to do so.
        var scrolls: Bool
        /// A note's view, so its words can be revised in place (the answer as it is written).
        var note: NSHostingView<NoteBox>?
        /// Present only while the owner has expanded this note for reading.
        var compactFrame: CGRect?
        func setMarkPaper(_ color: String?) {
            guard let host = mark.contentView as? NSHostingView<NoteMark>, host.rootView.paper != color else { return }
            host.rootView.paper = color
        }
        /// An action is under it: it is off the screen until the action is over.
        var underAction = false

        init(name: String, page: NSPanel, shape: Shape, scrolls: Bool, tools: NoteTools?) {
            self.name = name
            self.page = page
            self.shape = shape
            self.scrolls = scrolls
            self.tools = tools
            mark = OverlayPanel(frame: Canvas.markFrame(for: page.frame, shape: shape, tools: tools != nil),
                                clickThrough: false, allowsKey: false)
            mark.level = NSWindow.Level(rawValue: NSWindow.Level.aboveMenuBar.rawValue - 1)
        }

        func visible(_ show: Bool) {
            if show {
                page.orderFrontRegardless()
                mark.orderFrontRegardless()
            } else {
                page.orderOut(nil)
                mark.orderOut(nil)
            }
        }
    }

    /// The model's answer: a note like any other, under this name. Only one at a time.
    static let answer = "answer"
    /// More words are coming for the answer on screen.
    private var answerStreaming = false
    /// Closing a streaming answer is final for its request. Later tokens,
    /// retries and a finishing message cannot put it back on the screen.
    private(set) var dismissed = Set<String>()
    /// Run once per new task. The caller can retain the returned results as bounded,
    /// same-chat observations for a follow-up. Never include local-only replies.
    @discardableResult
    func beginRequest(preserving ids: Set<String> = []) -> [NoteState] {
        cancelNoteStream()
        var retired = [NoteState]()
        for name in items.keys.sorted() where !ids.contains(name) {
            guard items[name]?.tools?.clearOnNextTask == true else { continue }
            if let snapshot = note(name) { retired.append(snapshot) }
            clear(name)
        }
        // A kept reply needs its own identity before the next stream uses "answer".
        keepAnswer()
        interruptedDraft = nil
        closedDrafts.removeAll()
        closedStream = nil
        dismissed.removeAll()
        return retired
    }
    func dismiss(_ name: String) {
        if writing?.name == name { closedStream = writing?.ticket }
        if writing?.name == name || interruptedDraft?.name == name,
           let words = items[name]?.note?.rootView.text {
            closedDrafts.append(words)
        }
        dismissed.insert(name)
        clear(name)
    }
    /// What the answer on screen is about, and which way it grows as it is written: away from
    /// that, never over it.
    private var answerAbout: CGRect?
    private var answerGrowth = Growth()

    /// Which edges of the answer stay put as it is written: the ones nearest what it is about.
    struct Growth: Equatable {
        /// Its right edge stays and it widens leftwards.
        var left = false
        /// Its bottom stays and it lengthens upwards.
        var up = false
    }

    private var aside = false
    private var items: [String: Item] = [:]
    private var counter = 0
    private var rules: WKContentRuleList?
    private var compiling = true
    private var pending: [String: UUID] = [:]
    var history: History?
    /// Records what would be shown without opening any window (self-tests).
    var dryRun = false
    /// The bar's reserved zone (AppKit global points), or nil while the bar is away.
    var reservedZone: () -> CGRect? = { nil }
    /// True while the owner is being asked something: items stay hidden, new ones included.
    private var hidden = false

    init(compile: @MainActor (@escaping @MainActor (WKContentRuleList?) -> Void) -> Void = Canvas.compileRules) {
        compile { [weak self] rules in
            self?.rules = rules
            self?.compiling = false
        }
    }

    private static func compileRules(_ finish: @escaping @MainActor (WKContentRuleList?) -> Void) {
        // Blocks every load but inline data, so a drawing can never fetch or send anything.
        let list = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]"#
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "wingsuit-offline", encodedContentRuleList: list) { rules, _ in
            MainActor.assumeIsolated { finish(rules) }
        }
    }

    var isEmpty: Bool { items.isEmpty }

    func note(_ id: String) -> NoteState? {
        guard id != Self.answer, let item = items[id], item.tools?.origin != .reply else { return nil }
        // A partial edit is not a verified observation or a successful tool result.
        guard let view = writing?.name == id ? writing?.previous : item.note?.rootView else { return nil }
        return NoteState(id: id, text: view.text, color: view.color)
    }

    var notes: [NoteState] { items.keys.sorted().compactMap { note($0) } }

    /// Comparison only. Keep the owner's words, ordering, quantities and typography on the
    /// actual note. A dash next to a number is a sign, not a list marker.
    struct NoteContent {
        let lines: [String]
        let bulleted: Bool

        init(_ text: String) {
            var entries: [String] = []
            var marked = true
            for line in text.split(whereSeparator: \.isNewline) {
                let tokens = line.split(whereSeparator: \.isWhitespace)
                guard let first = tokens.first else { continue }
                let body: String
                if ["-", "*", "+", "–", "—", "•", "◦", "▪", "‣"].contains(String(first)) {
                    body = tokens.dropFirst().joined(separator: " ")
                } else if first.first == "•" {
                    body = String(tokens.joined(separator: " ").dropFirst())
                } else {
                    marked = false
                    body = tokens.joined(separator: " ")
                }
                if !body.isEmpty { entries.append(body) }
            }
            lines = entries
            bulleted = !entries.isEmpty && marked
        }
    }

    /// Explicit local screenshots can include the note paper and its close
    /// button. The composer, Settings and answers are always excluded.
    func allNotesVisible(on screen: NSScreen) -> Bool {
        notes.allSatisfy {
            guard let page = items[$0.id]?.page else { return false }
            return page.isVisible && screen.frame.contains(page.frame)
        }
    }

    func noteWindows(on screen: NSScreen) -> [CGWindowID] {
        notes.flatMap { note -> [CGWindowID] in
            guard let item = items[note.id], item.page.isVisible, item.page.screen == screen else { return [] }
            return [item.page, item.mark].compactMap {
                $0.isVisible && $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil
            }
        }
    }

    /// No redrawing, shifting or reconstructing the words from model memory.
    /// Check every target before updating the first, then read the color back.
    @discardableResult
    func tint(_ ids: [String], color: String) -> Bool {
        guard !dryRun, !hidden, !ids.isEmpty, NoteLook.rgb(color) != nil, ids.allSatisfy({ note($0) != nil }) else { return false }
        for id in ids {
            guard let host = items[id]?.note else { return false }
            var box = host.rootView
            box.color = color.uppercased()
            host.rootView = box
            items[id]?.setMarkPaper(box.color)
            host.needsDisplay = true
        }
        return ids.allSatisfy { note($0)?.color == color.uppercased() }
    }
    /// Global AppKit coordinates of the visible annotations.
    var visibleFrames: [String: CGRect] {
        items.compactMapValues { $0.page.isVisible ? $0.page.frame : nil }
    }

    /// Whether a frame (AppKit global points) stays out of the bar's reserved zone.
    func isClearOfBar(_ frame: CGRect) -> Bool {
        guard let zone = reservedZone() else { return true }
        return !frame.intersects(zone)
    }

    /// The zone kept for the bar: 360 by 220 points from the bar's top edge down, centred on it,
    /// together with whatever the bar's panel covers now. Its questions appear in this space.
    static func reservedZone(aroundBar bar: CGRect) -> CGRect? {
        guard !bar.isEmpty else { return nil }
        return CGRect(x: bar.midX - 180, y: bar.maxY - 220, width: 360, height: 220).union(bar)
    }

    /// Fit the frame before looking for a previous drawing. Notes use an explicit
    /// ID for edits, so overlapping frames alone never erase someone else's note.
    static func arrange(_ frame: CGRect, shape: Shape, in screen: CGRect, avoiding zone: CGRect?,
                        among shown: [(name: String, frame: CGRect, shape: Shape)]) -> (place: CGRect, replaces: String?)? {
        guard let place = fit(frame, shape: shape, in: screen, avoiding: zone) else { return nil }
        return (place, replacement(for: place, shape: shape, among: shown.filter { $0.name != answer }))
    }

    /// The item already showing that something of `shape` at `frame` would stand in for: the same
    /// kind, in the same place. Asking again where a note is replaces that note instead of
    /// stacking a second one on it, or being refused.
    static func replacement(for frame: CGRect, shape: Shape, among shown: [(name: String, frame: CGRect, shape: Shape)]) -> String? {
        let candidates = shown.compactMap { item -> (String, CGFloat)? in
            guard item.shape == shape else { return nil }
            let overlap = item.frame.intersection(frame)
            guard !overlap.isNull else { return nil }
            let shared = overlap.width * overlap.height
            let areas = (frame.width * frame.height, item.frame.width * item.frame.height)
            // Marks are often close together (two arrows from one note), so a mark replaces only
            // one in nearly the same place; a note or drawing replaces one it mostly covers.
            let enough = shape == .mark ? max(areas.0, areas.1) * 0.85 : min(areas.0, areas.1) * 0.5
            return shared >= enough ? (item.name, shared) : nil
        }
        return candidates.max { $0.1 < $1.1 }?.0
    }

    // MARK: - Size and place

    private static func noteBounds(in screen: CGRect) -> CGRect {
        screen.insetBy(dx: Tuning.noteMargin, dy: Tuning.noteMargin)
            .divided(atDistance: controlGutter, from: .minXEdge).remainder
    }

    /// Keep a strip outside the paper for close, drag and pin.
    private static let controlGutter = NoteLook.inset + NoteMark.size / 2

    private static func bounds(for shape: Shape, in screen: CGRect) -> CGRect {
        if shape == .mark { return screen }
        return noteBounds(in: screen)
    }

    /// Where an item of `shape` asked for at `frame` really goes: within its size limits, inside
    /// `visible` (a note or drawing a little in from its edges, so its X shows whole), and clear of
    /// the bar's `zone`. A note or a drawing that would cover the bar is moved the shortest way out
    /// of its zone; a mark, which must stay over what it points at, is refused there (nil), as is
    /// anything too small for its X or with no room left.
    static func fit(_ frame: CGRect, shape: Shape, in screen: CGRect, avoiding zone: CGRect?) -> CGRect? {
        let visible = bounds(for: shape, in: screen)
        guard frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite,
              frame.width >= 22, frame.height >= 22, !visible.isEmpty else { return nil }
        var size = frame.size
        if shape == .drawing {
            size.width = min(size.width, Tuning.drawingLargest.width)
            size.height = min(size.height, Tuning.drawingLargest.height)
        }
        size.width = min(size.width, visible.width)
        size.height = min(size.height, visible.height)
        // Keep its top left where it was asked for, inside the screen.
        var placed = CGRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        placed.origin.x = min(max(placed.minX, visible.minX), visible.maxX - size.width)
        placed.origin.y = min(max(placed.minY, visible.minY), visible.maxY - size.height)
        let protected = zone.map { shape == .mark ? $0 : $0.union($0.offsetBy(dx: controlGutter, dy: 0)) }
        guard let zone = protected, placed.intersects(zone) else { return placed }
        guard shape != .mark else { return nil }
        let gap: CGFloat = 12
        let moves = [
            placed.offsetBy(dx: 0, dy: zone.minY - gap - placed.maxY),
            placed.offsetBy(dx: zone.maxX + gap - placed.minX, dy: 0),
            placed.offsetBy(dx: zone.minX - gap - placed.maxX, dy: 0),
            placed.offsetBy(dx: 0, dy: zone.maxY + gap - placed.minY),
        ].filter { visible.contains($0) && !$0.intersects(zone) }
        let nearest = moves.min { hypot($0.minX - placed.minX, $0.minY - placed.minY) < hypot($1.minX - placed.minX, $1.minY - placed.minY) }
        return nearest
    }

    /// A note's size for `text`, asked for at `width`: no wider than its words need, within
    /// `Tuning.noteNarrowest`...`noteWidest`, as tall as its words up to `tallest`, past which it
    /// scrolls. A note still being written (`streaming`) is measured with its dot, so the dot
    /// wrapping onto a line of its own never pushes the words out of the box.
    /// With `keep`, the note is never smaller than `width` by `atLeastHeight` (within the limits):
    /// a size the model asked for is kept, and only grows to fit the words.
    static func noteSize(_ text: String, width: CGFloat, tallest: CGFloat, streaming: Bool = false,
                         keep: Bool = false, atLeastHeight: CGFloat = 0) -> (size: CGSize, scrolls: Bool) {
        let padding = NoteLook.padding.leading + NoteLook.padding.trailing
        let font = NSFont.systemFont(ofSize: NoteLook.textSize)
        let dot = streaming ? ceil((NoteBox.dot as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NoteBox.dotSize)]).width) : 0
        let lines = String(NoteBox.styled(text).characters).components(separatedBy: "\n")
        let longest = lines.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let tight = ceil(longest) + dot + padding + 2
        let insets = NoteLook.insets(for: tight)
        let natural = tight + insets.leading + insets.trailing - padding
        var wide = keep ? min(max(width, Tuning.noteNarrowest), Tuning.noteWidest)
            : min(max(width, Tuning.noteNarrowest), Tuning.noteWidest, max(natural, 38))
        var height = measuredHeight(text, width: wide, streaming: streaming)
        if height > tallest && wide < NoteLook.drawerMinimumWidth {
            wide = NoteLook.drawerMinimumWidth
            height = measuredHeight(text, width: wide, streaming: streaming)
        }
        let floor = keep ? min(atLeastHeight, tallest) : 0
        return (CGSize(width: wide, height: min(tallest, max(36, height, floor))), height > tallest)
    }

    /// The final size was already fitted clear of the composer. Keep its
    /// top edge and width while the visible lines fill the page downwards.
    static func writingFrame(in place: CGRect, measured: CGFloat, minimum: CGFloat) -> CGRect {
        let height = min(place.height, max(36, minimum, measured))
        return CGRect(x: place.minX, y: place.maxY - height, width: place.width, height: height)
    }

    /// Lays notes out to measure them, never shown.
    private static let measuring = NSHostingView(rootView: NoteBox(text: "", tallest: .greatestFiniteMagnitude))

    private static func measuredHeight(_ text: String, width: CGFloat, streaming: Bool, stableTail: String = "") -> CGFloat {
        measuring.rootView = NoteBox(text: text, tallest: .greatestFiniteMagnitude, streaming: streaming,
                                     width: width, stableTail: stableTail)
        return ceil(measuring.fittingSize.height)
    }

    /// Keep the same paper and window. Grow in the nearest free space with a
    /// comfortable line length and enough room for the entire final paragraph.
    static func readerFrame(_ text: String, compact: CGRect, in screen: CGRect, avoiding zone: CGRect?) -> CGRect {
        let available = noteBounds(in: screen)
        let wide = min(available.width, max(610, compact.width))
        let tall = max(compact.height, floor(available.height * 0.84))
        var sizes = [CGSize(width: wide, height: tall)]
        if let zone, available.intersects(zone) {
            let beside = max(zone.minX - available.minX, available.maxX - zone.maxX) - 12
            let across = max(zone.minY - available.minY, available.maxY - zone.maxY) - 12
            if beside >= compact.width { sizes.append(CGSize(width: min(wide, beside), height: tall)) }
            if across >= compact.height { sizes.append(CGSize(width: wide, height: min(tall, across))) }
        }
        for size in sizes.sorted(by: { $0.width * $0.height > $1.width * $1.height }) {
            let ideal = measuredHeight(text, width: size.width, streaming: false) + NoteLook.drawerHeight + 2
            let height = min(size.height, max(ideal, compact.height))
            let proposed = CGRect(x: compact.minX, y: compact.maxY - height, width: size.width, height: height)
            if let fit = fit(proposed, shape: .note, in: screen, avoiding: zone) { return fit }
        }
        return compact
    }

    /// A mark stays on its target. Notes and drawings have their X outside.
    static func markFrame(for page: CGRect, shape: Shape = .note, tools: Bool = false) -> CGRect {
        let size = NoteMark.size
        let offset = shape == .mark ? NoteLook.inset : -NoteLook.inset
        let extra = tools ? NoteMark.toolsHeight : 0
        return CGRect(x: page.minX + offset - size / 2, y: page.maxY - NoteLook.inset - size / 2 - extra,
                      width: size, height: size + extra)
    }

    // MARK: - Showing

    @MainActor
    private final class Load: NSObject, WKNavigationDelegate {
        var navigation: WKNavigation?
        var succeeded: Bool?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            succeeded = navigation === self.navigation
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            succeeded = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            succeeded = false
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            succeeded = false
        }
    }

    /// The type scale a drawing starts from, so a model's HTML reads like the notes unless it sets
    /// its own style. Its inline CSS overrides any of it.
    static let baseStyle = """
    html,body{margin:0;padding:0;background:transparent;overflow:hidden;\
    font:16px/1.45 -apple-system,system-ui,sans-serif;color:#171717;-webkit-font-smoothing:antialiased;text-wrap:pretty}
    *{box-sizing:border-box}
    h1{font-size:22px;line-height:1.25;font-weight:650;margin:0 0 .4em}
    h2{font-size:19px;line-height:1.3;font-weight:650;margin:0 0 .4em}
    h3{font-size:16px;font-weight:650;margin:0 0 .3em}
    p{margin:0 0 .6em}p:last-child{margin-bottom:0}
    ul,ol{margin:0 0 .6em;padding-left:1.3em}li{margin:.15em 0}
    small{font-size:13px}
    """

    /// The page a drawing is shown in: its HTML on the base type scale.
    static func document(_ html: String) -> String {
        "<!doctype html><html><head><meta charset=\"utf-8\"><style>\(baseStyle)</style></head><body>\(html)</body></html>"
    }

    private struct Draft {
        let ticket: UUID
        let name: String
        let previous: NoteBox?
        let frame: CGRect
        var updated: ContinuousClock.Instant
    }
    private var writing: Draft?
    private var interruptedDraft: (name: String, text: String)?
    private var closedDrafts: [String] = []
    private var closedStream: UUID?

    private func nextName() -> String {
        repeat { counter += 1 } while items["note-\(counter)"] != nil || pending["note-\(counter)"] != nil
        return "note-\(counter)"
    }

    /// Render only real, decoded, requested note text. Reuse the native paper
    /// while it grows, and leave the final call to the ordinary tool checks.
    func streamNote(_ json: String, ticket: UUID, progress: TaskProgress, place: (ActionArguments) -> CGRect) {
        guard !dryRun, !hidden, !aside, !Task.isCancelled, ticket != closedStream,
              writing == nil || writing?.ticket == ticket else { return }
        let now = ContinuousClock.now
        if let writing, now - writing.updated < .milliseconds(80) { return }
        // A provider may send one complete object. Its verified call below
        // handles the reveal without first flashing the entire note.
        if let last = json.last(where: { !$0.isWhitespace }), last == "}" || last == "\"" { return }
        guard let part = NoteStream.partial(json), progress.presentationRefusal(part) == nil,
              case .show(var display) = progress.notePlan(part, editingExisting: part.id.flatMap(note) != nil),
              let partial = display.text, let boundary = partial.lastIndex(where: { $0.isWhitespace }) else { return }
        let prefix = String(partial[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { return }
        var text = prefix
        if let id = display.id, let writing, writing.name != id { cancelNoteStream(ticket) }
        if closedDrafts.contains(where: { NoteStream.matches($0, text) }) { return }
        if display.id == nil {
            if let draft = interruptedDraft, NoteStream.matches(draft.text, text) { display.id = draft.name }
            else if writing == nil, notes.contains(where: { $0.text.hasPrefix(text) }) { return }
        }
        let name = display.id ?? writing?.name ?? nextName()
        guard !dismissed.contains(name), items[name]?.tools?.origin != .reply,
              items[name] == nil || items[name]?.note != nil else { return }
        // A partial rewrite cannot tell us which later lines are unchanged.
        // Show live appends immediately and diff replacements once validated.
        if let old = items[name]?.note?.rootView.text,
           !text.hasPrefix(old) || text == old { return }
        // A transport chunk may contain many words. Advance one word per
        // display tick and let the validated call drain the remainder.
        let oldCount = items[name]?.note?.rootView.text.count ?? 0
        let next = text.dropFirst(oldCount).drop(while: { $0.isWhitespace })
        if let boundary = next.firstIndex(where: { $0.isWhitespace }) {
            text = String(text[..<boundary])
        }
        display.id = name
        let asked = place(display)
        guard let screen = Self.screen(for: asked)?.visibleFrame else { return }
        let size = Self.noteSize(text, width: asked.width, tallest: min(Tuning.noteTallest, screen.height * 0.6),
                                 streaming: true)
        let proposed = CGRect(x: asked.minX, y: asked.maxY - size.size.height, width: size.size.width, height: size.size.height)
        guard let fit = Self.fit(proposed, shape: .note, in: screen, avoiding: reservedZone()) else { return }
        let frame = freeNoteFrame(fit, named: name, in: screen)
        if writing == nil {
            writing = Draft(ticket: ticket, name: name, previous: items[name]?.note?.rootView,
                            frame: items[name]?.page.frame ?? frame, updated: now)
        }
        writing?.updated = now
        put(name, words: text, frame: frame, scrolls: size.scrolls, streaming: true,
            color: display.color ?? writing?.previous?.color)
    }

    /// An explicit interruption preserves a new, readable fragment, but never
    /// overwrites a completed note. A rejected or malformed call rolls back.
    func cancelNoteStream(_ ticket: UUID? = nil) {
        if ticket == nil || ticket == closedStream { closedStream = nil }
        guard let draft = writing, ticket == nil || draft.ticket == ticket else { return }
        writing = nil
        guard let item = items[draft.name], let current = item.note?.rootView, current.streaming else { return }
        if let old = draft.previous {
            put(draft.name, words: old.text, frame: draft.frame, scrolls: old.scrolls, streaming: false, color: old.color)
        } else if ticket == nil {
            interruptedDraft = (draft.name, current.text)
            put(draft.name, words: current.text, frame: item.page.frame, scrolls: current.scrolls,
                streaming: false, color: current.color)
        } else { clear(draft.name) }
    }

    /// Shows a note (`kind` note or label, with `plainText` as its words) or a drawing (`html`) at
    /// `frame`, fitted to its limits, the screen and the bar (`fit`). A new item is prepared off
    /// screen; an existing one with the same id stays until the new one is ready. Clearing, hiding
    /// or superseding a pending item invalidates its ticket.
    func show(html: String, in frame: CGRect, id: String? = nil, kind: String? = nil, color: String? = nil,
              plainText: String? = nil, taskResult: Bool = false,
              isCurrent: () -> Bool = { true }) async -> (id: String?, message: String) {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, "Not shown: provide nonempty HTML.")
        }
        let shape = Shape(kind: kind)
        let words = shape == .note ? plainText?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if shape == .note && Self.NoteContent(words ?? "").lines.isEmpty {
            return (nil, "Not shown: provide note content beyond list markers.")
        }

        // Its size and place: a note sized to its words, everything within its limits, on the
        // screen it was asked for and clear of the bar; then what it replaces, where it lands.
        var frame = frame
        var id = id
        if shape == .note, let words {
            if closedStream != nil || closedDrafts.contains(where: { NoteStream.matches($0, words) }) {
                return (nil, "Not shown: the owner closed it. Do not reopen it.")
            }
            if let id, let writing, writing.name != id { cancelNoteStream(writing.ticket) }
            if id == nil {
                if let draft = interruptedDraft, NoteStream.matches(draft.text, words) { id = draft.name }
                if let writing, writing.previous == nil { id = writing.name }
                if let id, let page = items[id]?.page {
                    frame.origin = CGPoint(x: page.frame.minX, y: page.frame.maxY - frame.height)
                }
            }
        }
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) } ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? frame
        var asked = frame
        var scrolls = false
        if let words, !words.isEmpty, frame.width >= 22, frame.height >= 22 {
            let note = Self.noteSize(words, width: frame.width, tallest: min(Tuning.noteTallest, visible.height * 0.6),
                                     keep: false)
            asked = CGRect(x: frame.minX, y: frame.maxY - note.size.height, width: note.size.width, height: note.size.height)
            scrolls = note.scrolls
        }
        let shown = items.compactMap { name, item in item.page.isVisible ? (name, item.page.frame, item.shape) : nil }
        guard let arranged = Self.arrange(asked, shape: shape, in: visible, avoiding: reservedZone(), among: shown) else {
            if asked.width < 22 || asked.height < 22 { return (nil, "Not shown: make it at least 22 points each way.") }
            return (nil, shape == .mark ? "Not shown: that spot is under Wingsuit's bar." : "Not shown: there is no free space clear of Wingsuit's bar.")
        }
        let name: String
        if let id = id ?? (shape == .note ? nil : arranged.replaces), !id.isEmpty {
            name = id
        } else {
            name = nextName()
        }
        guard !dismissed.contains(name) else { return (nil, "Not shown: the owner closed it. Do not reopen it.") }
        let newNote = items[name] == nil || (writing?.name == name && writing?.previous == nil)
        guard items[name]?.tools?.origin != .reply,
              !taskResult || newNote || items[name]?.tools?.origin == .result else {
            return (nil, "Not shown: use a separate ID for this result.")
        }
        let place = shape == .note ? freeNoteFrame(arranged.place, named: name, in: visible) : arranged.place
        let ticket = UUID()
        pending[name] = ticket
        defer { if pending[name] == ticket { pending[name] = nil } }
        @MainActor func interrupted() -> String? {
            guard !Task.isCancelled, !hidden, pending[name] == ticket, isCurrent() else {
                return "Not shown: the drawing was dismissed, superseded or interrupted. Check the latest request."
            }
            return nil
        }
        if let problem = interrupted() { return (nil, problem) }
        let moved = abs(place.minX - frame.minX) > 1 || abs(place.maxY - frame.maxY) > 1
            || (shape != .note && (abs(place.width - frame.width) > 1 || abs(place.height - frame.height) > 1))
        let shownMessage = "Shown as \(name)\(moved ? ", fitted on screen clear of Wingsuit's bar" : ""). The owner can move or close it."
        if dryRun {
            history?.record(.note, "would show \(name)")
            return (name, "Practice: would show \(name).")
        }

        if let words, !words.isEmpty {
            // The model's own note, the same as its answers; shown again under its name, its
            // words change in place.
            guard isClearOfBar(place) else { return (nil, "Not shown: place it away from Wingsuit's bar.") }
            if name == Self.answer { answerStreaming = false }
            if shape == .note, name != Self.answer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
               writing == nil || writing?.name == name, items[name] == nil || items[name]?.note != nil {
                let before = items[name]?.note?.rootView
                let frames = NoteStream.frames(from: before?.text ?? "", to: words)
                let stream = writing?.ticket ?? ticket
                let interval = min(112, 2000 / max(1, frames.count))
                var height = items[name]?.page.frame.height ?? 0
                for fragment in frames {
                    if writing == nil {
                        writing = Draft(ticket: stream, name: name, previous: before,
                                        frame: items[name]?.page.frame ?? place, updated: .now)
                    }
                    let text = fragment.text
                    let width = writing?.previous == nil
                        ? min(place.width, Self.noteSize(text, width: place.width, tallest: place.height, streaming: true).size.width)
                        : place.width
                    let measured = Self.measuredHeight(text, width: width, streaming: true, stableTail: fragment.tail)
                    var frame = Self.writingFrame(in: place, measured: measured, minimum: height)
                    frame.size.width = width
                    height = frame.height
                    put(name, words: text, frame: frame, scrolls: measured > frame.height, streaming: true,
                        color: color ?? before?.color, stableTail: fragment.tail)
                    pending[name] = ticket
                    try? await Task.sleep(for: .milliseconds(interval))
                    guard writing?.ticket == stream, interrupted() == nil else {
                        cancelNoteStream(stream)
                        return (nil, "Not shown: writing was interrupted. Check the latest request.")
                    }
                }
            }
            guard isClearOfBar(place), interrupted() == nil else {
                if let writing, writing.name == name { cancelNoteStream(writing.ticket) }
                return (nil, "Not shown: the workspace changed during writing.")
            }
            put(name, words: words, frame: place, scrolls: scrolls, streaming: false, color: color)
            items[name]?.tools?.committed(taskResult: taskResult, newNote: newNote)
            if writing?.name == name { writing = nil }
            if interruptedDraft?.name == name { interruptedDraft = nil }
            history?.record(.note, "showed \(name) (\(Int(place.width))x\(Int(place.height)) pt)")
            let paper = note(name)?.color ?? NoteLook.defaultPaper
            return (name, shownMessage + " Paper: \(paper).")
        }
        // A drawing: drawn by WebKit, offline, in a window prepared off the screen.
        let page = Self.page(place, scrolls: false)
        do {
            let deadline = ContinuousClock.now + .seconds(5)
            while compiling && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                if let problem = interrupted() { return (nil, problem) }
            }
            guard let rules else {
                return (nil, "Not shown: offline drawing protection is unavailable. Give a plain answer instead.")
            }
            let configuration = WKWebViewConfiguration()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.add(rules)
            let web = WKWebView(frame: CGRect(origin: .zero, size: place.size), configuration: configuration)
            web.setValue(false, forKey: "drawsBackground")
            if shape == .drawing {
                // Clip every WebKit layer, including a body background behind an
                // independently rounded gradient. Leave pointer annotations alone.
                web.wantsLayer = true
                web.layer?.cornerRadius = NoteLook.corner
                web.layer?.cornerCurve = .continuous
                web.layer?.masksToBounds = true
            }
            let load = Load()
            web.navigationDelegate = load
            defer { web.navigationDelegate = nil }
            load.navigation = web.loadHTMLString(Self.document(html), baseURL: URL(string: "about:blank"))
            while load.navigation != nil && load.succeeded == nil && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                if let problem = interrupted() {
                    web.stopLoading()
                    return (nil, problem)
                }
            }
            guard load.succeeded == true else {
                web.stopLoading()
                return (nil, "Not shown: the drawing could not load. Give a plain answer instead.")
            }
            page.contentView = web
        }
        if let problem = interrupted() { return (nil, problem) }
        // The owner may have carried the bar over this spot while it loaded.
        guard isClearOfBar(place) else { return (nil, "Not shown: place it away from Wingsuit's bar.") }
        let item = present(name: name, page: page, shape: shape, scrolls: false)
        item.setMarkPaper(color)
        guard item.page.isVisible else {
            item.visible(false)
            return (nil, "Not shown: the drawing could not be presented.")
        }
        items.updateValue(item, forKey: name)?.visible(false)
        history?.record(.note, "showed \(name) (\(Int(place.width))x\(Int(place.height)) pt)")
        return (name, shownMessage)
    }

    // MARK: - The answer

    /// Reuse the original windows, pin, scroll position and mark. The reply stays
    /// excluded from note screenshots and model context even under its new ID.
    private func keepAnswer() {
        guard let item = items.removeValue(forKey: Self.answer) else { return }
        answerStreaming = false
        let name = nextName()
        item.name = name
        items[name] = item
        if let host = item.note {
            var box = host.rootView
            box.streaming = false
            if item.scrolls { box.toggleSize = { [weak self] in self?.toggleReader(name) } }
            host.rootView = box
        }
    }

    /// Writes the model's answer beside the work, or grows the one being written. A new answer
    /// (the last one was complete) is placed afresh beside `anchor` (AppKit global points), or
    /// beside the front window, as `answerFrame` says. Empty words do nothing: there is never an
    /// empty note.
    func say(_ text: String, streaming: Bool, beside anchor: CGRect?) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !dryRun, !dismissed.contains(Self.answer) else { return }
        let current = answerStreaming ? items[Self.answer] : nil
        if current == nil {
            clear(Self.answer)
            answerAbout = anchor ?? Self.frontWindow()
        }
        answerStreaming = streaming
        let visible = Self.screen(for: current?.page.frame ?? answerAbout ?? .zero)?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let width = min(Tuning.noteWidth, Self.noteBounds(in: visible).width)
        let note = Self.noteSize(words, width: width, tallest: min(Tuning.noteTallest, visible.height * 0.6),
                                 streaming: streaming)
        let placed = Self.answerFrame(note.size, current: current?.page.frame, growth: answerGrowth, about: answerAbout,
                                      in: visible, avoiding: reservedZone())
        answerGrowth = placed.growth
        let frame = freeNoteFrame(placed.frame, named: Self.answer, in: visible)
        put(Self.answer, words: words, frame: frame, scrolls: note.scrolls, streaming: streaming, color: nil)
    }

    /// No more words are coming for the answer (it ended or was stopped): its dot goes, and the
    /// box closes up from the edge away from what it is about.
    func finishAnswer() {
        guard answerStreaming else { return }
        answerStreaming = false
        guard let item = items[Self.answer], let box = item.note?.rootView else { return }
        let page = item.page.frame
        let visible = Self.screen(for: page)?.visibleFrame ?? page
        let width = min(page.width, Self.noteBounds(in: visible).width)
        let note = Self.noteSize(box.text, width: width, tallest: min(Tuning.noteTallest, visible.height * 0.6))
        let placed = Self.answerFrame(note.size, current: page, growth: answerGrowth, about: answerAbout,
                                      in: visible, avoiding: reservedZone())
        put(Self.answer, words: box.text, frame: placed.frame, scrolls: note.scrolls, streaming: false, color: nil)
    }

    /// Where the answer goes, `size` being what its words so far need. A new one (`current` nil)
    /// is placed beside `about` for the width it can grow to (`Tuning.noteWidth`), so the spot
    /// chosen for its first words still holds it once it is written; its box is drawn at its
    /// words' width against the edge nearest what it is about. As words arrive it keeps that edge
    /// and its top (its bottom, when it is above what it is about), never narrower than it was.
    /// Only if growing would carry it over what it is about or the bar (it ran into the screen's
    /// edge) is it placed afresh. Placed over what it is about from the start (nothing beside it
    /// fits, or the owner carried it there), it grows inward from the chosen corner.
    static func answerFrame(_ size: CGSize, current: CGRect?, growth: Growth, about: CGRect?, in screen: CGRect,
                            avoiding zone: CGRect?) -> (frame: CGRect, growth: Growth) {
        let zone = zone.map { $0.union($0.offsetBy(dx: controlGutter, dy: 0)) }
        let visible = noteBounds(in: screen)
        let width = min(visible.width, max(size.width, current?.width ?? 0))
        let height = min(visible.height, size.height)
        if let current {
            var frame = CGRect(x: growth.left ? current.maxX - width : current.minX,
                               y: growth.up ? current.minY : current.maxY - height, width: width, height: height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - height)
            let overAbout = about.map { frame.intersects($0) && !current.intersects($0) } ?? false
            if !overAbout, !(zone.map(frame.intersects) ?? false) { return (frame, growth) }
        }
        let room = CGSize(width: min(visible.width, max(width, Tuning.noteWidth)), height: height)
        let spot = beside(about, size: room, in: visible, avoiding: zone)
        let growth: Growth
        if let about, !spot.intersects(about) {
            growth = Growth(left: spot.midX < about.midX, up: spot.minY >= about.maxY)
        } else {
            // A full-screen window has no free side. Keep the outside edges of the
            // corner fixed, even when the first token needs only a tiny note.
            growth = Growth(left: spot.midX > visible.midX, up: spot.midY < visible.midY)
        }
        let frame = CGRect(x: growth.left ? spot.maxX - width : spot.minX, y: spot.minY,
                           width: width, height: height)
        return (frame, growth)
    }

    // MARK: - Putting things on the screen

    /// The window an item is drawn in.
    private static func page(_ frame: CGRect, scrolls: Bool) -> OverlayPanel {
        let page = OverlayPanel(frame: frame, clickThrough: !scrolls, allowsKey: false)
        page.level = NSWindow.Level(rawValue: NSWindow.Level.aboveMenuBar.rawValue - 3)
        return page
    }

    /// Shows the note `name` with `words` at `frame`, or changes the one already showing under
    /// that name in place, with no new window.
    private func put(_ name: String, words: String, frame: CGRect, scrolls: Bool, streaming: Bool, color: String?,
                     compactFrame: CGRect? = nil, stableTail: String = "") {
        let color = color ?? (name == Self.answer ? nil : NoteLook.defaultPaper)
        var box = NoteBox(text: words, tallest: frame.height, scrolls: scrolls, streaming: streaming, width: frame.width,
                          color: color, expanded: compactFrame != nil, stableTail: stableTail)
        box.reveal = name == Self.answer && !streaming && items[name] == nil
        if scrolls && !streaming { box.toggleSize = { [weak self] in self?.toggleReader(name) } }
        if let item = items[name], let hosting = item.note {
            pending[name] = nil
            hosting.rootView = box
            item.compactFrame = compactFrame
            item.setMarkPaper(color)
            item.page.setFrame(frame, display: true)
            hosting.frame = CGRect(origin: .zero, size: frame.size)
            // The window's shadow follows the box, which may have just changed size.
            item.page.invalidateShadow()
            item.mark.setFrame(Self.markFrame(for: frame, tools: item.tools != nil), display: true)
            item.scrolls = scrolls
            item.page.ignoresMouseEvents = aside || !scrolls
            if shows(item) { item.visible(true) }
            return
        }
        let page = Self.page(frame, scrolls: scrolls)
        page.hasShadow = true
        let hosting = NSHostingView(rootView: box)
        // Canvas measures every update. A later intrinsic resize would grow the
        // window down from its top edge, past the lower edge we just fitted.
        hosting.sizingOptions = []
        page.contentView = hosting
        let item = present(name: name, page: page, shape: .note, scrolls: scrolls)
        item.note = hosting
        item.setMarkPaper(color)
        items.updateValue(item, forKey: name)?.visible(false)
    }

    private func toggleReader(_ name: String) {
        guard !aside, !hidden, let item = items[name], item.scrolls, let box = item.note?.rootView,
              !box.streaming, let screen = item.page.screen?.visibleFrame else { return }
        let compact = item.compactFrame
        let target = compact ?? Self.readerFrame(box.text, compact: item.page.frame, in: screen, avoiding: reservedZone())
        guard let place = Self.fit(target, shape: .note, in: screen, avoiding: reservedZone()) else { return }
        let frame = freeNoteFrame(place, named: name, in: screen)
        put(name, words: box.text, frame: frame, scrolls: true, streaming: false, color: box.color,
            compactFrame: compact == nil ? item.page.frame : nil)
    }

    /// Native notes can stay beside a question. Custom HTML and drawings step
    /// aside until the decision is over. No overlay may cover the composer.
    private func shows(_ item: Item) -> Bool {
        // Native notes sit below the composer. Moving the bar across one
        // must not hide it indefinitely after a click or an approval.
        !item.underAction && (item.shape == .note || (!hidden && isClearOfBar(item.page.frame.union(item.mark.frame))))
    }

    /// Puts an item on the screen or takes it off, as `shows` says, leaving it be if it already is.
    private func refresh(_ item: Item) {
        let show = shows(item)
        if show != item.page.isVisible { item.visible(show) }
    }

    private func present(name: String, page: NSPanel, shape: Shape, scrolls: Bool) -> Item {
        let tools = shape == .note ? NoteTools(name == Self.answer ? .reply : .requested) : nil
        let item = Item(name: name, page: page, shape: shape, scrolls: scrolls, tools: tools)
        tools?.copyText = { [weak self, weak item] in
            guard let self, let item, self.items[item.name] === item, let words = item.note?.rootView.text else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(words, forType: .string)
        }
        let host = NSHostingView(rootView: NoteMark(
            close: { [weak self, weak item] in
                guard let self, let item, items[item.name] === item else { return }
                dismiss(item.name)
            },
            carry: { [weak self, weak item] delta in
                guard let self, let item, items[item.name] === item, !aside, !hidden else { return }
                pending[item.name] = nil
                move(item, by: delta)
            }, tools: tools))
        host.sizingOptions = []
        item.mark.contentView = host
        item.mark.ignoresMouseEvents = aside
        item.page.ignoresMouseEvents = aside || !scrolls
        item.visible(shows(item))
        return item
    }

    /// The owner carries an item by its X: kept on its screen and out of the bar's zone.
    private func move(_ item: Item, by delta: CGSize) {
        guard let visible = item.page.screen?.visibleFrame else { return }
        let bounds = Self.bounds(for: item.shape, in: visible)
        var frame = item.page.frame.offsetBy(dx: delta.width, dy: delta.height)
        frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - frame.height)
        let target = Self.markFrame(for: frame, shape: item.shape, tools: item.tools != nil)
        guard isClearOfBar(frame.union(target)) else { return }
        item.page.setFrameOrigin(frame.origin)
        item.mark.setFrameOrigin(target.origin)
    }

    func clear(_ id: String? = nil) {
        if id == Self.answer, !dismissed.contains(Self.answer), items[Self.answer]?.tools?.pinned == true {
            keepAnswer()
            return
        }
        if id == nil || writing?.name == id { writing = nil }
        if id == nil || interruptedDraft?.name == id { interruptedDraft = nil }
        if let id { pending[id] = nil } else { pending.removeAll() }
        if id == nil || id == Self.answer { answerStreaming = false }
        let names = id.map { [$0] } ?? Array(items.keys)
        for name in names {
            guard let item = items.removeValue(forKey: name) else { continue }
            item.visible(false)
        }
    }

    /// Hides everything while the owner is asked something, and brings it back afterwards.
    func hideAll(_ hide: Bool) {
        guard hide != hidden else { return }
        hidden = hide
        if hide { pending.removeAll() }
        for item in items.values { refresh(item) }
    }

    /// While Wingsuit clicks, drags or scrolls, or checks what is under a point, nothing on the
    /// canvas may take the event or be what is found there: the model cannot see it (Wingsuit's
    /// windows are left out of its screenshots). Nothing takes a click meanwhile, and an item
    /// that one of `points` (AppKit global points) falls on, X included, is off the screen until
    /// the action is over.
    func stepAside(_ aside: Bool, at points: [CGPoint] = []) {
        self.aside = aside
        for item in items.values {
            item.mark.ignoresMouseEvents = aside
            item.page.ignoresMouseEvents = aside || !item.scrolls
            let covered = item.page.frame.union(item.mark.frame).insetBy(dx: -2, dy: -2)
            item.underAction = aside && points.contains { covered.contains($0) }
            refresh(item)
        }
    }

    // MARK: - Beside the work

    /// Keep existing notes and their close buttons reachable. Prefer the nearest
    /// free edge to the requested location. Never shrink a note to make it fit.
    static func freeNoteFrame(_ frame: CGRect, in screen: CGRect, avoiding zone: CGRect?,
                              occupied: [CGRect]) -> CGRect {
        let gap: CGFloat = 12
        let cards = occupied.filter { screen.intersects($0) }.map {
            $0.insetBy(dx: -gap, dy: -gap).union($0.offsetBy(dx: controlGutter + gap, dy: 0))
        }
        let zone = zone.map { $0.union($0.offsetBy(dx: controlGutter, dy: 0)) }
        guard cards.contains(where: frame.intersects) else { return frame }
        let bounds = noteBounds(in: screen)
        func fits(_ candidate: CGRect) -> Bool {
            bounds.contains(candidate) && !(zone.map(candidate.intersects) ?? false) &&
                !cards.contains(where: candidate.intersects)
        }
        var candidates: [CGRect] = []
        for card in cards {
            candidates += [
                frame.offsetBy(dx: 0, dy: card.minY - frame.maxY - 1),
                frame.offsetBy(dx: 0, dy: card.maxY - frame.minY + 1),
                frame.offsetBy(dx: card.minX - frame.maxX - 1, dy: 0),
                frame.offsetBy(dx: card.maxX - frame.minX + 1, dy: 0)
            ]
        }
        for x in [bounds.minX, bounds.maxX - frame.width] {
            for y in [bounds.minY, bounds.maxY - frame.height] {
                candidates.append(CGRect(origin: CGPoint(x: x, y: y), size: frame.size))
            }
        }
        func distance(_ candidate: CGRect) -> CGFloat { hypot(candidate.minX - frame.minX, candidate.minY - frame.minY) }
        return candidates.filter(fits).min { distance($0) < distance($1) } ?? frame
    }

    private func freeNoteFrame(_ frame: CGRect, named name: String, in screen: CGRect) -> CGRect {
        let occupied = items.compactMap { id, item in
            id != name && item.shape != .mark ? item.page.frame.union(item.mark.frame) : nil
        }
        return Self.freeNoteFrame(frame, in: screen, avoiding: reservedZone(), occupied: occupied)
    }

    /// Where a note of `size` goes beside `anchor` (AppKit global points): on the side away from
    /// the bar, inside the visible screen and clear of the bar's `zone`. When nothing beside it
    /// fits (a window that fills the screen), inside its corners, the one away from the bar first.
    static func beside(_ anchor: CGRect?, size: CGSize, in visible: CGRect, avoiding zone: CGRect?) -> CGRect {
        let bar = zone.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: visible.midX, y: visible.maxY)
        func awayFirst(_ frames: [CGRect]) -> [CGRect] {
            frames.sorted { hypot($0.midX - bar.x, $0.midY - bar.y) > hypot($1.midX - bar.x, $1.midY - bar.y) }
        }
        func fits(_ frame: CGRect) -> Bool {
            visible.contains(frame) && !(zone.map(frame.intersects) ?? false)
        }
        let w = size.width, h = size.height, gap: CGFloat = 14
        var candidates: [CGRect] = []
        if let a = anchor {
            // Beside it, its top edge level with the anchor's top, kept on the screen up and down.
            func level(_ x: CGFloat) -> CGRect {
                var frame = CGRect(x: x, y: a.maxY - h, width: w, height: h)
                frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - h)
                return frame
            }
            candidates += awayFirst([level(a.maxX + gap), level(a.minX - gap - w)])
            candidates += awayFirst([CGRect(x: a.midX - w / 2, y: a.minY - gap - h, width: w, height: h),
                                     CGRect(x: a.midX - w / 2, y: a.maxY + gap, width: w, height: h)])
            let inset: CGFloat = 24
            candidates += awayFirst([
                CGRect(x: a.maxX - w - inset, y: a.minY + inset, width: w, height: h),
                CGRect(x: a.minX + inset, y: a.minY + inset, width: w, height: h),
                CGRect(x: a.maxX - w - inset, y: a.maxY - h - 60, width: w, height: h),
                CGRect(x: a.minX + inset, y: a.maxY - h - 60, width: w, height: h),
            ])
        }
        let inset: CGFloat = 40
        candidates += awayFirst([
            CGRect(x: visible.maxX - w - inset, y: visible.minY + inset, width: w, height: h),
            CGRect(x: visible.minX + inset, y: visible.minY + inset, width: w, height: h),
            CGRect(x: visible.maxX - w - inset, y: visible.maxY - h - inset, width: w, height: h),
            CGRect(x: visible.minX + inset, y: visible.maxY - h - inset, width: w, height: h),
        ])
        if let frame = candidates.first(where: fits) { return frame }
        // Nothing fits whole: the lower right of the screen, below the bar's zone if it reaches.
        var frame = CGRect(x: visible.maxX - w - inset, y: visible.minY + inset, width: w, height: h)
        if let zone, frame.intersects(zone) { frame.origin.y = max(visible.minY, zone.minY - gap - h) }
        frame.origin.x = max(frame.minX, visible.minX)
        frame.origin.y = min(frame.minY, visible.maxY - h)
        return frame
    }

    /// The frame (AppKit global points) of the window the owner is working in: the frontmost
    /// app's front window, or the topmost window of any other app when Wingsuit itself is in
    /// front. Read from the window list, which needs no permission.
    static func frontWindow() -> CGRect? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ours = Int(getpid())
        let front = NSWorkspace.shared.frontmostApplication.map { Int($0.processIdentifier) }
        let normal = windows.filter {
            ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowOwnerPID as String] as? Int) != ours
                && (($0[kCGWindowAlpha as String] as? Double) ?? 1) > 0
        }
        let frames: [(pid: Int?, frame: CGRect)] = normal.compactMap { window in
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 120, rect.height > 80 else { return nil }
            return (window[kCGWindowOwnerPID as String] as? Int, rect)
        }
        guard let chosen = frames.first(where: { $0.pid == front }) ?? frames.first else { return nil }
        return Executor.appKitRect(fromAX: chosen.frame)
    }

    private static func screen(for rect: CGRect) -> NSScreen? {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { $0.frame.contains(centre) } ?? NSScreen.main
    }
}
