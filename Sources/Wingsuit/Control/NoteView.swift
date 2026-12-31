import AppKit
import Observation
import SwiftUI

/// One native surface for answers and notes. The controls live outside the paper.
enum NoteLook {
    /// The words of a note.
    static let textSize: CGFloat = 16
    static let lineSpacing: CGFloat = 4
    static let corner: CGFloat = 13
    static let inset: CGFloat = 16
    static let buttonRadius: CGFloat = 11
    static let padding = EdgeInsets(top: 9, leading: 13, bottom: 9, trailing: 13)
    static func insets(for width: CGFloat) -> EdgeInsets {
        width >= Tuning.noteWidth ? EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16) : padding
    }
    static let drawerHeight: CGFloat = 42
    static let drawerMinimumWidth: CGFloat = 200
    static let defaultPaper = "#101014"
    static let defaultMark = "#1118D9"

    /// The note's paper and ink for a requested colour (#RRGGBB): that colour as the paper, with
    /// white or near-black ink, whichever reads on it. White paper and near-black ink otherwise.
    static func colors(for hex: String?) -> (paper: Color, ink: Color) {
        guard let rgb = rgb(hex), hex?.uppercased() != "#FFFFFF" else {
            return (.white, Color(red: 0.065, green: 0.102, blue: 0.267))
        }
        return (Color(red: rgb.0, green: rgb.1, blue: rgb.2), darkInk(on: rgb) ? .black : .white)
    }

    static func luminance(_ rgb: (Double, Double, Double)) -> Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
    }

    /// Choose whichever gives the higher WCAG contrast, including midtone paper.
    static func darkInk(on rgb: (Double, Double, Double)) -> Bool {
        let light = luminance(rgb) + 0.05
        return light / 0.05 >= 1.05 / light
    }

    /// The close control always follows the current paper, including recolors.
    static func markColor(paper: String?) -> String {
        guard let paper, rgb(paper) != nil, paper.uppercased() != "#FFFFFF" else { return defaultMark }
        return paper
    }

    @MainActor static func hex(_ color: Color) -> String? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let bytes = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
            Int((min(1, max(0, $0)) * 255).rounded())
        }
        return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
    }

    static func rgb(_ hex: String?) -> (Double, Double, Double)? {
        guard let hex, hex.utf8.count == 7, hex.first == "#", hex.dropFirst().allSatisfy(\.isHexDigit),
              let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        return (Double(value >> 16 & 255) / 255, Double(value >> 8 & 255) / 255, Double(value & 255) / 255)
    }
}

/// One uninterrupted edge. The separate close target never overlaps the first line.
struct NotePaper: Shape {
    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: NoteLook.corner, style: .continuous).path(in: rect)
    }
}

/// A completed response may arrive in a single packet. Reveal the validated
/// content in place without announcing each fragment or changing panel size.
struct WrittenText: View {
    let content: AttributedString
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var progress = 0
    @State private var settled = false

    var body: some View {
        let length = content.characters.count
        let complete = reduced || settled || Theme.standIn || length < 4 || length > 8192
        let final = Text(content).frame(maxWidth: .infinity, alignment: .leading)
        if complete {
            final
        } else {
            final.hidden()
                .overlay(alignment: .topLeading) {
                    Text(fragment(length)).frame(maxWidth: .infinity, alignment: .leading)
                        .allowsHitTesting(false)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(content))
                .task {
                    let ticks = min(30, max(5, length / 3))
                    for tick in 1..<ticks {
                        progress = max(1, length * tick / ticks)
                        do { try await Task.sleep(for: .milliseconds(26)) } catch { return }
                    }
                    settled = true
                }
        }
    }

    private func fragment(_ length: Int) -> AttributedString {
        let end = content.characters.index(content.startIndex, offsetBy: min(progress, length))
        var visible = AttributedString(content[..<end])
        visible += NoteBox.cursor(accent)
        return visible
    }
}

/// The note itself. This is the model's own writing on the screen. A note taller than `tallest`
/// scrolls: while it is being written the newest words stay in view, and a finished one opens at
/// its top. While words are still coming, a small dot marks where they will appear.
struct NoteBox: View {
    let text: String
    let tallest: CGFloat
    var scrolls = false
    var streaming = false
    var width: CGFloat = Tuning.noteWidth
    /// A requested colour for the paper (#RRGGBB), or nil for white.
    var color: String?
    var reveal = false
    var expanded = false
    var stableTail = ""
    var toggleSize: (() -> Void)?

    /// The dot after the last word while more are coming, and its size.
    static let dot = "\u{00a0}\u{25CF}"
    static let dotSize: CGFloat = 8

    static func cursor(_ color: Color) -> AttributedString {
        var dot = AttributedString(Self.dot)
        dot.font = .system(size: Self.dotSize)
        dot.foregroundColor = color
        dot.baselineOffset = 2
        return dot
    }

    private var accent: Color {
        NoteLook.rgb(color) == nil || color?.uppercased() == "#FFFFFF" ? Theme.cobalt : NoteLook.colors(for: color).ink
    }

    var body: some View {
        let look = NoteLook.colors(for: color)
        Group {
            if scrolls {
                NoteDrawer(width: width, height: tallest, ink: look.ink, streaming: streaming,
                           expanded: expanded, toggleSize: toggleSize, words: words(ink: look.ink))
                    // A completed stream opens at the start, even after following its tail.
                    .id(streaming)
            } else {
                words(ink: look.ink)
                    .frame(width: width)
                    .frame(maxHeight: tallest, alignment: .top)
            }
        }
            .background(look.paper)
            .clipShape(NotePaper())
            .overlay(NotePaper().stroke(look.ink.opacity(0.16), lineWidth: 1).allowsHitTesting(false))
            .tint(accent)
            .environment(\.colorScheme, NoteLook.rgb(color).map(NoteLook.darkInk) == false ? .dark : .light)
    }

    /// The model's Markdown as it reads: **bold**, *italics*, `code` and links inline, and a list
    /// item's "- " or "* " as a bullet. Anything that does not parse is shown as written.
    static func styled(_ text: String) -> AttributedString {
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.drop { $0 == " " }
            let indent = String(repeating: " ", count: line.count - trimmed.count)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                return indent + "\u{2022} " + trimmed.dropFirst(2)
            }
            if trimmed.hasPrefix("#") {
                let rest = trimmed.drop { $0 == "#" }
                if rest.first == " " { return indent + "**" + rest.drop { $0 == " " } + "**" }
            }
            return line
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: lines.joined(separator: "\n"), options: options)) ?? AttributedString(text)
    }

    private func words(ink: Color) -> some View {
        // The dot is part of the text, so it sits right after the last word wherever it wraps.
        let editing = streaming && !stableTail.isEmpty && text.hasSuffix(stableTail)
        var words = Self.styled(editing ? String(text.dropLast(stableTail.count)) : text)
        if streaming { words += Self.cursor(accent) }
        if editing { words += Self.styled(stableTail) }
        return Group {
            if reveal && !streaming {
                WrittenText(content: words, accent: accent).id(text)
            } else {
                Text(words)
            }
        }
            .font(.system(size: NoteLook.textSize))
            .lineSpacing(NoteLook.lineSpacing)
            .foregroundStyle(ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Let the cursor use the trailing inset instead of wrapping the
            // last word onto a temporary extra line.
            .padding(.trailing, streaming && width < Tuning.noteWidth ? -9 : 0)
            .padding(NoteLook.insets(for: width))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The paper stays put while the text scrolls. Edge fades indicate more text, but disappear
/// at either end so even the last line of an answer is readable above the controls.
private struct NoteDrawer<Words: View>: View {
    let width: CGFloat
    let height: CGFloat
    let ink: Color
    let streaming: Bool
    let expanded: Bool
    let toggleSize: (() -> Void)?
    let words: Words

    @State private var above = false
    @State private var below = true
    private enum End { case first, last }

    var body: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                Group {
                    if Theme.standIn {
                        // ImageRenderer cannot draw a platform scroll view.
                        words.frame(width: width)
                    } else {
                        ScrollView(.vertical) {
                            VStack(spacing: 0) {
                                Color.clear.frame(height: 1).id(End.first)
                                words
                                Color.clear.frame(height: 1).id(End.last)
                            }
                        }
                        .scrollIndicators(.visible)
                        .scrollBounceBehavior(.basedOnSize)
                        .defaultScrollAnchor(streaming ? .bottom : .top, for: .initialOffset)
                        .defaultScrollAnchor(streaming ? .bottom : nil, for: .sizeChanges)
                        .onScrollGeometryChange(for: Int.self) { geometry in
                            let visible = geometry.visibleRect
                            return (visible.minY > 1 ? 1 : 0) | (visible.maxY + 1 < geometry.contentSize.height ? 2 : 0)
                        } action: { _, mask in
                            above = mask & 1 != 0
                            below = mask & 2 != 0
                        }
                    }
                }
                .frame(width: width, height: max(1, height - NoteLook.drawerHeight), alignment: .top)
                .clipped()
                .mask {
                    VStack(spacing: 0) {
                        if above { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 16) }
                        Color.black
                        if below { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 20) }
                    }
                }
                HStack(spacing: 6) {
                    if !streaming {
                        Button { toggleSize?() } label: {
                            Label(expanded ? "Restore" : "Expand", systemImage: expanded
                                  ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .fixedSize().padding(.horizontal, 10).frame(height: 27)
                                .background(ink.opacity(0.09), in: Capsule())
                        }
                        .help(expanded ? "Return to compact size" : "Read in a larger note")
                    } else if width >= 200 {
                        Text("Writing")
                    }
                    Spacer(minLength: 0)
                    if width >= 265 && (above || below) { Text("Scroll").fontWeight(.regular) }
                    jump("Go to start", "chevron.up", available: above) { reader.scrollTo(End.first, anchor: .top) }
                    jump("Go to end", "chevron.down", available: below) { reader.scrollTo(End.last, anchor: .bottom) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(ink)
                .padding(.horizontal, 14)
                .frame(height: NoteLook.drawerHeight)
                .background(ink.opacity(0.028))
                .overlay(alignment: .top) { Rectangle().fill(ink.opacity(0.12)).frame(height: 1) }
            }
        }
        .frame(width: width, height: height)
    }

    private func jump(_ title: String, _ icon: String, available: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 27, height: 27).contentShape(Rectangle())
        }
        .disabled(!available).help(title).accessibilityLabel(title)
    }
}

struct NoteMarkIcon: View {
    let color: String
    var hovered = false

    var body: some View {
        let look = NoteLook.colors(for: color)
        Image(systemName: "xmark")
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(look.ink)
            .frame(width: 2 * NoteLook.buttonRadius, height: 2 * NoteLook.buttonRadius)
            .background(look.paper, in: .circle)
            .overlay(Circle().strokeBorder(look.ink.opacity(hovered ? 0.45 : 0.19), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
    }
}

/// A pin belongs to one piece of paper, independent of other tasks and notes.
@Observable @MainActor final class NoteTools {
    /// Only Wingsuit can assign a result. A requested note remains the owner's
    /// even when a later task edits its content or changes the paper.
    enum Origin { case requested, result, reply }
    var origin: Origin
    var pinned = false
    var copyText: () -> Void = {}

    init(_ origin: Origin = .requested) { self.origin = origin }

    var clearOnNextTask: Bool { origin != .requested && !pinned }

    /// Only a committed note can take ownership of a temporary result.
    /// Streaming previews and interrupted edits leave the original policy intact.
    func committed(taskResult: Bool, newNote: Bool) {
        guard origin != .reply else { return }
        if !taskResult { origin = .requested }
        else if newNote { origin = .result }
    }
}

/// A click closes the item. A drag moves it. Hosted separately so the rest can pass clicks through.
struct NoteMark: View {
    static let size: CGFloat = 26
    static let toolsHeight: CGFloat = 24
    var close: () -> Void
    /// The pointer moved this far (AppKit points, y up) while the mark was held.
    var carry: (CGSize) -> Void = { _ in }
    var paper: String?
    var tools: NoteTools?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered = false
    @State private var last: CGPoint?
    @State private var carried = false

    var body: some View {
        VStack(spacing: 0) {
            if let tools {
                closeButton
                    .contextMenu { actions(tools) }
                    .accessibilityAction(named: Text("Copy Text")) { tools.copyText() }
                    .accessibilityAction(named: Text(tools.pinned ? "Unpin Note" : "Pin Note")) { tools.pinned.toggle() }
                Menu { actions(tools) } label: {
                    let palette = NoteLook.colors(for: NoteLook.markColor(paper: paper))
                    Image(systemName: tools.pinned ? "pin.fill" : "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .frame(width: 21, height: 21)
                        .background(palette.paper, in: .circle)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: Self.size, height: Self.toolsHeight)
                .opacity(hovered || tools.pinned ? 1 : 0)
                .help("Note tools").accessibilityLabel("Note tools")
            } else { closeButton }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    @ViewBuilder private func actions(_ tools: NoteTools) -> some View {
        Button(action: tools.copyText) { Label("Copy Text", systemImage: "doc.on.doc") }
        Button { tools.pinned.toggle() } label: {
            Label(tools.pinned ? "Unpin Note" : "Pin Note", systemImage: tools.pinned ? "pin.slash" : "pin")
        }
        Divider()
        Button(action: close) { Label("Close Note", systemImage: "xmark") }
    }

    private var closeButton: some View {
        NoteMarkIcon(color: NoteLook.markColor(paper: paper), hovered: hovered)
            .opacity(tools == nil || hovered || carried ? 1 : 0.16)
            .animation(reduced ? nil : .easeOut(duration: 0.14), value: hovered)
            .frame(width: Self.size, height: Self.size)
            .contentShape(.circle)
            .pointerStyle(carried ? .grabActive : .link)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    // The window moves under the pointer, so the pointer is read from the screen.
                    let pointer = NSEvent.mouseLocation
                    if let last, carried || hypot(value.translation.width, value.translation.height) > 3 {
                        carried = true
                        carry(CGSize(width: pointer.x - last.x, height: pointer.y - last.y))
                    }
                    if carried || last == nil { last = pointer }
                }
                .onEnded { _ in
                    if !carried { close() }
                    last = nil
                    carried = false
                })
            .help(tools == nil ? "Close, or drag to move" : "Close, drag to move, or right-click for note tools")
            .accessibilityLabel("Close")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
    }
}
