import AppKit
import WingsuitKernel
@testable import Wingsuit

/// Checks for what makes basic tasks work ("open Safari and search X"): telling which app is in
/// front, waits that end the moment an app's window shows, a trailing line break typed as
/// Return, Return without a question in a browser's own address bar only, the key-by-key
/// fallback's safety and read-back, and Esc twice. Nothing is posted to the Mac, no app is
/// opened, and the owner's windows are never moved; the only things read from the Mac are which
/// apps are installed and running.
@MainActor
enum BasicTaskChecks {
    static func run(executor: Executor) async {
        checkFrontApp()
        await checkTyping(executor: executor)
        checkReturnQuestion()
        checkKeyFallback()
        checkLineBreaks()
        checkEscape()
    }

    private static func check(_ name: String, _ passed: Bool) { WingsuitTests.check(name, passed) }

    /// Safari runs from a path that differs from /Applications/Safari.app (a link to the copy that
    /// runs): it must still count as in front. Judged by bundle identifier.
    private static func checkFrontApp() {
        let listed = URL(fileURLWithPath: "/Applications/Safari.app")
        let running = URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app")
        check("Safari in front is recognised through the path it runs from",
              Executor.isSameApp(listed, bundleID: "com.apple.Safari", bundleURL: running))
        check("another app in front is not taken for Safari",
              !Executor.isSameApp(listed, bundleID: "com.apple.TextEdit", bundleURL: URL(fileURLWithPath: "/System/Applications/TextEdit.app")))
        // This Mac's own copy, when Safari happens to be running (it is never started here).
        if let found = Executor.findApp("Safari")?.url,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first {
            check("this Mac's running Safari is the Safari Wingsuit finds (\(app.bundleURL?.path ?? "no path"))",
                  Executor.isSameApp(found, bundleID: app.bundleIdentifier, bundleURL: app.bundleURL))
        }
        check("the app in front can be named for the model", !Executor.frontAppLine().isEmpty)
    }

    private static func checkTyping(executor: Executor) async {
        let split = { (text: String) in Executor.typedLines(text).map(Executor.trailingReturn) }
        check("a trailing line break is typed as Return", split("weather in Paris\n").map { $0.lines == ["weather in Paris"] && $0.enter } == true)
        check("CRLF at the end is one Return", split("query\r\n").map { $0.lines == ["query"] && $0.enter } == true)
        check("several line breaks at the end are one Return", split("query\n\n").map { $0.lines == ["query"] && $0.enter } == true)
        check("a line break inside the text stays in it", split("Dear Jo,\nThanks").map { $0.lines == ["Dear Jo,", "Thanks"] && !$0.enter } == true)
        check("only a line break is just Return", split("\n").map { $0.lines == [""] && $0.enter } == true)
        // Practice describes it without posting anything.
        if let seen = try? ControlSelfTest.grey() {
            let said = await executor.perform(ToolCall(id: "s", name: "type_text", arguments: Data(#"{"text":"weather\n"}"#.utf8)), seen: seen)
            // A password being typed somewhere on this Mac meanwhile still stops it, as it should;
            // where this Mac's keyboard is in an editor that takes several lines, the line break
            // is one more new line instead.
            check("practice says Return follows the text (\(said))",
                  said == "Would type 7 characters and then press Return." || said == "Would type 8 characters."
                    || said.contains("password"))
        }
        // In an editor that takes several lines every line break is text, the last one too: no
        // Return that could send. Elsewhere one at the end is the Return that ends an entry.
        let plan = { (text: String, several: Bool, app: String) in
            Executor.typedLines(text).map { Executor.lineBreaks($0, severalLines: several, bundleID: app) }
        }
        check("a search ending in a line break is the text, then Return",
              plan("weather\n", false, "com.apple.Safari").map { $0.lines == ["weather"] && $0.enter && !$0.soft } == true)
        check("a mail body ending in a line break keeps every line break as a new line, and presses no Return",
              plan("Hi Jo,\n\nThanks\n", true, "com.apple.mail").map {
                  $0.lines == ["Hi Jo,", "", "Thanks", ""] && !$0.enter && $0.soft } == true)
        check("only a line break, in a mail body, is a new line, not a Return",
              plan("\n", true, "com.apple.mail").map { $0.lines == ["", ""] && !$0.enter && $0.soft } == true)
        check("in Messages a line break at the end stays the Return that sends, which asks",
              plan("on my way\n", true, "com.apple.MobileSMS").map { $0.lines == ["on my way"] && $0.enter && !$0.soft } == true
                && Executor.returnQuestion(bundleID: "com.apple.MobileSMS", appName: "Messages", context: Executor.FocusContext()) != nil)
        check("read back finds the typed text", Executor.readBack("hello", before: "", after: "hello"))
        check("read back needs the text to be new", !Executor.readBack("hello", before: "hello", after: "hello"))
        check("read back finds it among other text", Executor.readBack("world", before: "hello ", after: "hello world"))
        check("read back with Windows line endings", Executor.readBack("a\nb", before: "x ", after: "x a\r\nb"))
        check("read back of missing text fails", !Executor.readBack("hello", before: nil, after: "help"))
    }

    /// Return asks where it may send or submit, and goes ahead in a browser's own address and
    /// search bar, as in any app's own single-line field.
    private static func checkReturnQuestion() {
        var bar = Executor.FocusContext()
        bar.role = "AXTextField"
        bar.known = true
        check("Return in a browser's address bar goes without a question",
              Executor.returnQuestion(bundleID: "com.apple.Safari", appName: "Safari", context: bar) == nil
                && Executor.returnQuestion(bundleID: "com.google.Chrome", appName: "Google Chrome", context: bar) == nil)
        var page = bar
        page.inWebArea = true
        check("A web field alone does not identify a submission",
              Executor.returnQuestion(bundleID: "com.apple.Safari", appName: "Safari", context: page) == nil)
        // Whether or not a command was typed there earlier in the run, Return in a terminal asks.
        check("Return in a terminal asks",
              Executor.returnQuestion(bundleID: "com.apple.Terminal", appName: "Terminal", context: bar)?.question.lowercased().contains("run") == true)
        check("Return in Messages asks", Executor.returnQuestion(bundleID: "com.apple.MobileSMS", appName: "Messages", context: bar) != nil)
        var compose = bar
        compose.inCompose = true
        check("Return in a window for writing a message asks", Executor.returnQuestion(bundleID: "com.apple.mail", appName: "Mail", context: compose) != nil)
        var body = bar
        body.role = "AXTextArea"
        check("A text area alone does not identify a send", Executor.returnQuestion(bundleID: "com.apple.mail", appName: "Mail", context: body) == nil)
        check("missing focus by itself does not trigger Return review",
              Executor.returnQuestion(bundleID: "com.apple.Safari", appName: "Safari", context: Executor.FocusContext()) == nil)
    }

    private static func checkKeyFallback() {
        func decision(_ facts: Executor.FocusFacts) -> ConsequenceGate.Decision {
            ConsequenceGate.decide(ConsequenceGate.typing(facts))
        }
        check("missing AX focus alone does not prompt", decision(.init()) == .allow)
        check("a generic focused container alone does not prompt",
              decision(.init(readable: true, role: "AXGroup")) == .allow)
        check("keys go to a web page field Wingsuit could not write directly",
              decision(.init(readable: true, role: "AXTextField", takesText: true, inWebArea: true)) == .allow)
        check("an opaque web view alone does not prompt",
              decision(.init(readable: true, role: "AXWebArea", inWebArea: true)) == .allow)
        check("no keys near a secret field",
              decision(.init(readable: true, role: "AXStaticText", secret: true)) == .block)
        checkPlaceToType()
    }

    /// "A place to type" inside a web page, judged from synthetic focus facts (the focus first,
    /// then the elements around it) by the one test the writer uses too (`TextEvidence`): never
    /// any app's own rule. Each case is what an app's Accessibility reports, not a named app.
    private static func checkPlaceToType() {
        typealias E = TextEvidence
        func facts(_ chain: [E], caret: Bool = false) -> Executor.FocusFacts { Executor.FocusFacts.judged(chain: chain, caret: caret) }
        func types(_ chain: [E], caret: Bool = false) -> Bool { ConsequenceGate.decide(ConsequenceGate.typing(facts(chain, caret: caret))) == .allow }
        let page = E(role: "AXWebArea")
        let editableDocument = E(role: "AXWebArea", valueSettable: true)
        // The live failure of 2026-12-18: a message body whose whole document is editable.
        check("keys go into a web document that is editable as a whole (its value can be set)",
              types([editableDocument]) && facts([editableDocument]).takesSeveralLines)
        check("keys go into a caret in a paragraph of such a document",
              types([E(role: "AXStaticText"), E(role: "AXGroup"), editableDocument]))
        check("keys go into a part of a page inside an editor (it names its editable ancestor)",
              types([E(role: "AXGroup", editableAncestor: true), E(role: "AXGroup"), page])
                && types([E(role: "AXParagraph", highestEditableAncestor: true), page]))
        check("keys go into a caret line, a movable selection, or text that can be replaced",
              types([E(role: "AXGroup", insertionPoint: true), page]) && types([E(role: "AXGroup", rangeSettable: true), page])
                && types([E(role: "AXGroup", selectedTextSettable: true), page]))
        check("keys go into an element marked editable or content-editable",
              types([E(role: "AXGroup", editable: true), page]) && types([E(role: "AXGroup", contentEditable: true), page]))
        check("keys go into a web text box, which takes several lines when it is a text area",
              types([E(role: "AXTextArea"), page]) && facts([E(role: "AXTextArea"), page]).takesSeveralLines
                && !facts([E(role: "AXTextField"), page]).takesSeveralLines)
        check("no keys into a link, a button or plain text of a page, even with a selection showing",
              !types([E(role: "AXLink"), E(role: "AXGroup"), page]) && !types([E(role: "AXButton"), page])
                && !types([E(role: "AXStaticText"), page], caret: true))
        check("no keys into a page's slider, whose value is not text",
              !types([E(role: "AXSlider", valueSettable: true), E(role: "AXGroup"), page]))
        // WebKit lets the value of a grid, its cells, a list box or a menu item be set when the
        // page does not mark it read-only; letters there are the page's shortcuts.
        check("no keys into a web grid, list or menu whose value can be set",
              !types([E(role: "AXLink"), E(role: "AXCell", valueSettable: true), E(role: "AXRow"),
                      E(role: "AXTable", valueSettable: true), E(role: "AXGroup"), page])
                && !types([E(role: "AXStaticText"), E(role: "AXList", valueSettable: true), page])
                && !types([E(role: "AXMenuItem", valueSettable: true), page])
                && !types([E(role: "AXRow"), E(role: "AXOutline", valueSettable: true), page]))
        check("a table inside an editable document still takes text",
              types([E(role: "AXStaticText"), E(role: "AXCell", valueSettable: true), E(role: "AXTable", valueSettable: true), editableDocument]))
        check("no keys into a part marked not editable, even inside an editor",
              !types([E(role: "AXGroup", contentEditable: false), E(role: "AXGroup", editableAncestor: true), editableDocument])
                && !types([E(role: "AXGroup", editable: false), editableDocument]))
        check("only the page itself and what is inside it count, not the window around it",
              !types([E(role: "AXStaticText"), page, E(role: "AXScrollArea", valueSettable: true)]))
        check("outside web pages a caret is enough, and it takes several lines",
              types([E(role: "AXGroup"), E(role: "AXWindow")], caret: true)
                && facts([E(role: "AXGroup"), E(role: "AXWindow")], caret: true).takesSeveralLines)
        // What History is told when typing is refused: roles and attributes, never any text.
        let refused = facts([E(role: "AXStaticText", listed: ["AXValue"]), E(role: "AXGroup", subrole: "AXDocument"),
                             E(role: "AXWebArea", valueSettable: false, editableAncestor: false, listed: ["AXValue", "AXEditableAncestor"])])
        check("the diagnostic line gives the role chain and which attributes exist and can be set (\(refused.diagnostic))",
              refused.diagnostic == "AXStaticText > AXGroup/AXDocument > AXWebArea (web page: yes, place to type: no); "
                + "AXStaticText: AXValue; AXGroup/AXDocument: none; AXWebArea: AXValue, AXEditableAncestor empty")
        check("the diagnostic line marks what can be set",
              facts([editableDocument]).diagnostic.hasSuffix("AXWebArea: AXValue settable"))
    }

    /// A line break inside text being written is a new line, not a send: Shift-Return with no
    /// question in an editor that takes several lines, except in Messages and terminals; plain
    /// Return, asked about, everywhere else.
    private static func checkLineBreaks() {
        check("line breaks in a mail body or document go in as new lines, unasked",
              Executor.softLineBreaks(multiline: true, bundleID: "com.apple.mail")
                && Executor.softLineBreaks(multiline: true, bundleID: "com.apple.Safari"))
        check("line breaks in a single-line field stay a Return that is asked about",
              !Executor.softLineBreaks(multiline: false, bundleID: "com.apple.Safari"))
        check("line breaks in Messages and terminals stay a Return that is asked about",
              !Executor.softLineBreaks(multiline: true, bundleID: "com.apple.MobileSMS")
                && !Executor.softLineBreaks(multiline: true, bundleID: "com.apple.Terminal"))
        check("a text area or an editable part of a page takes several lines",
              Executor.FocusFacts(readable: true, role: "AXTextArea", takesText: true).takesSeveralLines
                && Executor.FocusFacts(readable: true, role: "AXGroup", takesText: true, inWebArea: true).takesSeveralLines)
        check("a text field, a non-editable spot or an unreadable focus does not",
              !Executor.FocusFacts(readable: true, role: "AXTextField", takesText: true).takesSeveralLines
                && !Executor.FocusFacts(readable: true, role: "AXGroup").takesSeveralLines
                && !Executor.FocusFacts().takesSeveralLines)
        check("a new line stored as a line separator still matches the text written",
              FieldEdit(before: "", selection: NSRange(location: 0, length: 0), inserting: "Hi Jo,\nThanks")?
                .matches("Hi Jo,\u{2028}Thanks") == true
                && EditorKind.inserted("a\nb", before: "x", after: "xa\u{2028}b"))
    }

    private static func checkEscape() {
        var watch = EscapeWatch()
        let t0 = Moment.now
        let first = watch.pressed(at: t0)
        let second = watch.pressed(at: t0 + .seconds(0.5))
        let third = watch.pressed(at: t0 + .seconds(0.7))
        let late = watch.pressed(at: t0 + .seconds(2.0))
        check("Esc twice within a second stops, then counting starts over", !first && second && !third && !late)
    }
}
