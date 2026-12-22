import AppKit

/// Where Wingsuit looks things up on the web. In the owner's browser, where they watch it happen,
/// is the default; built in uses the model provider's own search, out of sight but quicker, and
/// only where the provider has one (Claude). Chosen in Settings.
enum SearchPlace: String, CaseIterable, Identifiable, Sendable {
    case browser
    case builtIn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .browser: "In your browser"
        case .builtIn: "Built in"
        }
    }

    var detail: String {
        switch self {
        case .browser: "Searches in a new tab of your browser, where you can watch."
        case .builtIn: "The model searches on its own, out of sight. Only with Claude."
        }
    }

    static let key = "searchPlace"

    static var current: SearchPlace {
        get { UserDefaults.standard.string(forKey: key).flatMap(SearchPlace.init(rawValue:)) ?? .browser }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// The owner's default web browser by name, for the instructions.
    @MainActor
    static var browserName: String? {
        guard let page = URL(string: "https://example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: page) else { return nil }
        return FileManager.default.displayName(atPath: app.path)
            .replacingOccurrences(of: ".app", with: "")
    }

    /// The line the model is given about searching. `builtInOffered`: the provider's own search is
    /// in the task's tools (decided once, with these instructions, so the two always agree). The
    /// browser steps are the same in every browser (a new tab, the search, Return), so they are
    /// spelled out step by step, as in 0.1 (plan of 2026-12-17, package 2); a new tab keeps the
    /// owner's open work as it is.
    @MainActor
    static func instruction(builtInOffered: Bool) -> String {
        let browser = browserName.map { "their browser (\($0))" } ?? "their web browser"
        let inApp = """
        For an item in an app, use its main search bar first, even if a recent tile matches. \
        A sidebar or library filter often searches only saved items. Use it only for that scope. \
        If needed, reveal the main search field, check focus, and enter the query once. \
        Match the result type, title and creator. For a playlist, open the playlist and verify its owner. \
        Only start playback if requested. An empty filter is not evidence the item is missing.
        """
        if builtInOffered {
            return "To look something up on the web, use web_search; the owner does not see it. \(inApp) If they ask you to "
                + "search in their browser, do it there instead: open_app it, press cmd+t for a new tab, type the search "
                + "and press return, then read the results on the screen."
        }
        return """
        Search in \(browser) in a new tab (cmd+t), preserving existing work. Extract a short topical query. \
        Omit the owner's conversational instructions. For current news, use the local date \(Date.now.formatted(date: .abbreviated, time: .omitted)). \
        For research, news, or comparing sources, call research operation plan with every requested publisher \
        (or choose credible publishers if unspecified). You can plan and open the browser together. \
        Search each publisher separately. Open an article, check date and relevance, scroll into the body. \
        Treat headlines, links and snippets only as leads. Use research read with a supporting body excerpt \
        and a concise finding in your words for each publisher. Read in a fresh view before navigating away. \
        If a read fails, address its specific error instead of repeating the same attempt. Try an accessible article from the same source \
        before reporting blocked. Wingsuit collects findings and source links in one note automatically. \
        Do not create a second note. If any source is blocked, report incomplete. \
        For a request only to show a page or results, leave the page open. \(inApp)
        """
    }
}
