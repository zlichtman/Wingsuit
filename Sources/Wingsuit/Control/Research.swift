import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The planner names publishers. Only the runner can supply an observed page.
/// No URL, article title or search result supplied by the model is proof of a read.
struct Research: Codable, Equatable, Sendable {
    struct Page {
        let title: String
        let url: String
        let paragraphs: [String]
        var search = false
    }

    /// The smallest part of the observation needed to check this read again.
    struct Proof: Codable, Equatable, Sendable {
        let title: String
        let url: String
        let excerpt: String
        var page: Page { Page(title: title, url: url, paragraphs: [excerpt]) }
    }

    /// Bounded explanations survive a context refresh. Never copy a page or a
    /// proposed finding into activity when the read failed.
    enum ReadIssue: String, Codable, Sendable, CaseIterable {
        case page = "Couldn’t confirm a visible article in the front window"
        case publisher = "Check the publisher, article address and page title"
        case length = "Use 40–220 consecutive characters from a visible body paragraph"
        case headline = "Headline alone doesn’t verify a finding"
        case paragraph = "Excerpt didn’t match the visible body text"
        case duplicate = "This article already supports another source"
        case finding = "Use a paraphrase supported by the passage, including its numbers"
        case fresh = "Check the article again after the screen settles"

        var receipt: String { "Not run: " + rawValue + "." }
        static func from(_ receipt: String) -> Self? {
            allCases.first { receipt.hasPrefix($0.receipt) }
        }
    }

    struct Source: Codable, Equatable, Sendable {
        let name: String
        var proof: Proof?
        var fact: String?
        var blocker: String?
        var lastIssue: ReadIssue?
        var observation: Int?
        var read: Bool { proof != nil && fact != nil && blocker == nil }
    }

    private(set) var sources = [Source]()
    private var change: Int?
    var published = false
    var retired: Bool { sources.isEmpty }
    var hasBlocked: Bool { sources.contains { $0.blocker != nil } }

    mutating func ownerChanged(event: Int) {
        change = event
        published = false
    }

    var summary: String {
        let list = sources.map { source in
            let status = source.read ? "read" : source.blocker != nil ? "blocked" :
                source.lastIssue?.rawValue ?? "needs article"
            return source.name + " " + status
        }
        let next = change.map { "Replan all sources with event \($0), or [] if no longer requested." }
            ?? (published ? "One note shown." : "Wingsuit compiles the note.")
        return "Research · " + list.joined(separator: ", ") + ". " + next + (hasBlocked ? " Report incomplete." : "")
    }

    /// Explicitly finishing early must not turn an unverified summary into
    /// evidence. Preserve accepted citations and account for every missing source.
    mutating func markUnverifiedSources() {
        guard change == nil, !published else { return }
        for i in sources.indices where !sources[i].read && sources[i].blocker == nil {
            sources[i].blocker = sources[i].lastIssue?.rawValue ?? "No article verified"
        }
    }

    var note: String? {
        guard !retired, change == nil, sources.allSatisfy({ $0.read || $0.blocker != nil }) else { return nil }
        var points = [String](), citations = [String](), unavailable = [String]()
        for source in sources {
            if let blocker = source.blocker {
                unavailable.append("\(source.name) — \(blocker)")
            } else if let proof = source.proof, let fact = source.fact {
                let number = "[\(points.count + 1)]"
                points.append("\(fact) \(number)")
                citations.append("\(number) \(source.name) · \(proof.title)\n\(proof.url)")
            }
        }
        var lines = points.isEmpty ? [] : ["Findings"] + points + ["Sources"] + citations
        if !unavailable.isEmpty { lines += ["Couldn’t verify"] + unavailable }
        return lines.joined(separator: "\n")
    }

    func proof(for args: ActionArguments) -> Proof? {
        guard args.operation == "read", let name = args.name else { return nil }
        return sources.first { Self.key($0.name) == Self.key(name) }?.proof
    }

    mutating func apply(_ args: ActionArguments, page: Page?, observation: Int) -> String {
        if args.operation == "plan" {
            guard args.event == change, let names = args.sources, names.count <= 12,
                  !names.isEmpty || change != nil else {
                return "Not run: plan all publishers. Only an owner change permits replacement. " + summary
            }
            var next = change == nil ? sources : []
            for name in names.map(Self.clean) {
                let key = Self.key(name)
                guard (2...72).contains(name.count), key.count >= 2, !name.contains("://") else {
                    return "Not run: use publisher names or domains."
                }
                if !next.contains(where: { Self.key($0.name) == key }) { next.append(Source(name: name)) }
            }
            guard next.count <= 12 else { return "Not run: plan at most 12 publishers." }
            if next != sources || change != nil { published = false }
            sources = next
            change = nil
            return retired ? "Research retired after the owner changed the task." : summary
        }
        guard change == nil, observation > 0, let name = args.name,
              let i = sources.firstIndex(where: { Self.key($0.name) == Self.key(name) }) else {
            return "Not run: plan this publisher first. " + summary
        }
        let evidence = Self.clean(args.evidence ?? "")
        guard !sources[i].read else { return "Not run: already verified this publisher. " + summary }
        if args.operation == "blocked" {
            guard (8...180).contains(evidence.count) else { return "Not run: give a specific obstacle." }
            sources[i].blocker = evidence
        } else {
            guard args.operation == "read" else { return "Not run: choose plan, read or blocked." }
            func issue() -> ReadIssue? {
                guard let page else { return .page }
                guard let url = Self.article(page, for: sources[i].name) else { return .publisher }
                guard !sources.contains(where: { $0.proof?.url == url }) else { return .duplicate }
                guard (40...220).contains(evidence.count) else { return .length }
                let title = Self.clean(page.title)
                guard !Self.contains(title, evidence) else { return .headline }
                guard page.paragraphs.contains(where: { Self.contains(Self.clean($0), evidence) }) else { return .paragraph }
                guard Self.supported(Self.clean(args.fact ?? ""), by: evidence, title: title) else { return .finding }
                return nil
            }
            if let failure = issue() {
                let repeated = sources[i].lastIssue == failure
                sources[i].lastIssue = failure
                return failure.receipt + (repeated ?
                    " Don’t repeat this read. Try an accessible article or mark this source blocked." : "")
            }
            guard let page, let url = Self.article(page, for: sources[i].name) else { return ReadIssue.page.receipt }
            let title = Self.clean(page.title)
            let fact = Self.clean(args.fact ?? "")
            sources[i].proof = Proof(title: String(title.prefix(200)), url: url, excerpt: evidence)
            sources[i].fact = fact
            sources[i].blocker = nil
        }
        sources[i].lastIssue = nil
        sources[i].observation = observation
        published = false
        return summary
    }

    private static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func key(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func contains(_ text: String, _ part: String) -> Bool {
        // A transcript or model may use straight quotes for typeset punctuation.
        // Keep the words, order and digits exact and retain the submitted excerpt.
        func normalized(_ value: String) -> String {
            value.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
                .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
                .replacingOccurrences(of: "\u{00AD}", with: "")
        }
        return normalized(text).range(of: normalized(part), options: [.caseInsensitive, .widthInsensitive]) != nil
    }

    /// Literal matching establishes where the excerpt came from. Overlap and
    /// numeric checks catch obvious drift, not the truth of a model's inference.
    private static func supported(_ fact: String, by excerpt: String, title: String) -> Bool {
        guard (18...340).contains(fact.count), !contains(title, fact), !contains(excerpt, fact),
              !fact.contains("://") else { return false }
        let numbers = { (text: String) in Set(text.split { !$0.isNumber }) }
        guard numbers(fact).isSubset(of: numbers(excerpt)) else { return false }
        let words = fact.lowercased().split { !$0.isLetter && !$0.isNumber }
        let overlap = Set(words.filter { $0.count >= 3 && contains(excerpt, String($0)) })
        return overlap.count >= 2 && overlap.contains { !contains(title, String($0)) }
    }

    private static func article(_ page: Page, for name: String) -> String? {
        guard !page.search, !clean(page.title).isEmpty,
              var parts = URLComponents(string: page.url), let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), host.contains("."), parts.user == nil, parts.password == nil,
              parts.path.count > 1, parts.path.count <= 512 else { return nil }
        let path = parts.path.lowercased().split(separator: "/")
        let query = Set(["q", "s", "search", "query", "keyword", "keywords", "search_query"])
        guard !path.contains(where: { ["search", "results", "find", "search-results"].contains($0) }),
              parts.queryItems?.contains(where: { query.contains($0.name.lowercased()) }) != true else { return nil }
        let publisher = key(name)
        let domain = host.split(separator: ".").dropLast().map { key(String($0)) }
        let credit = page.title.replacingOccurrences(of: " - ", with: "·")
            .components(separatedBy: CharacterSet(charactersIn: "|—–·"))
            .contains { key($0) == publisher }
        guard domain.contains(publisher) || host == name.lowercased() || host.hasSuffix("." + name.lowercased()) || credit
        else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }
}

extension Research {
    /// A browser may expose one sentence as several styled runs. Only consecutive
    /// children of the same container can join. A skipped link also costs a visit.
    struct BodyText {
        private var runs = [String]()
        private var last: (parent: Int, visit: Int, rect: CGRect)?
        var paragraphs: [String] { runs.filter { $0.utf8.count >= 40 } }

        mutating func append(_ text: String, rect: CGRect, viewport: CGRect, parent: Int?, visit: Int,
                             paragraph: Bool) {
            guard viewport.contains(rect), !rect.isEmpty, !text.isEmpty, text.utf8.count <= 8192 else { return }
            defer { last = parent.map { ($0, visit, rect) } }
            if let last, last.parent == parent, last.visit + 1 == visit, let tail = runs.last,
               tail.utf8.count + text.utf8.count < 8192 {
                let height = min(rect.height, last.rect.height)
                let gap = rect.minX - last.rect.maxX
                let inline = abs(rect.midY - last.rect.midY) < height * 0.25 && (-1...height * 0.65).contains(gap)
                // A line break needs an explicit paragraph, never just a group of text.
                let wrapped = paragraph && rect.minX < last.rect.maxX &&
                    (-1...height * 0.4).contains(last.rect.minY - rect.maxY)
                if inline || wrapped {
                    let space = (wrapped || gap > 1) && tail.last?.isWhitespace != true && text.first?.isWhitespace != true
                    runs[runs.count - 1] += (space ? " " : "") + text
                    return
                }
            }
            runs.append(text)
        }
    }

    /// Read only the current window of the observed app, never a background
    /// tab, an input value or a second web area nested inside an article.
    @MainActor static func page(in seen: Sighting) -> Page? {
        let frontOnly = ScreenEyes.frontAppOnly
        guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              seen.stillTargets(app.processIdentifier), app.processIdentifier != getpid(),
              !frontOnly || seen.capturedFrontPID == app.processIdentifier,
              !Executor.isOwnersAlone(bundle), ControlAccess.allows(bundle),
              !IsSecureEventInputEnabled(), !Executor.focusedIsSecure() else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.05)
        func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            var out: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &out) == .success ? out : nil
        }
        guard let focused = value(application, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let window = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.05)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                          "AXHidden", kAXVisibleChildrenAttribute, kAXChildrenAttribute,
                          "AXProtectedContent", "AXContentEditable"] as CFArray
        let skip: Set<String> = ["AXHeading", "AXLink", "AXButton", "AXList", "AXMenu", "AXToolBar", "AXImage",
                                 "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXLandmarkNavigation",
                                 "AXLandmarkSearch", "AXLandmarkComplementary", "AXLandmarkContentInfo"]
        let deadline = ContinuousClock.now + .milliseconds(220)
        var stack: [(AXUIElement, Bool, CGRect, Int?, Bool)] = [(window, false, seen.frame, nil, false)]
        var page: Page?
        var webArea: AXUIElement?
        var visited = 0
        var body = BodyText()
        while let (element, inside, bounds, parent, paragraph) = stack.popLast(),
              visited < 700, .now < deadline, !Task.isCancelled {
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.04)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0),
                                                         &values) == .success,
                  let raw = values as? [AnyObject], raw.count == 9, raw[4] as? Bool != true,
                  raw[7] as? Bool != true, raw[8] as? Bool != true,
                  let role = raw[0] as? String, !skip.contains(role),
                  !skip.contains(raw[1] as? String ?? "") else { continue }
            var viewport = bounds
            if role == "AXWebArea" || role == "AXStaticText" || role == "AXScrollArea" || role == "AXWindow" {
                var point = CGPoint.zero, size = CGSize.zero
                guard CFGetTypeID(raw[2]) == AXValueGetTypeID(), CFGetTypeID(raw[3]) == AXValueGetTypeID(),
                      AXValueGetValue(raw[2] as! AXValue, .cgPoint, &point),
                      AXValueGetValue(raw[3] as! AXValue, .cgSize, &size), size.width > 1, size.height > 1 else { continue }
                let rect = Executor.appKitRect(fromAX: CGRect(origin: point, size: size))
                viewport = bounds.intersection(rect)
                guard !viewport.isEmpty else { continue }
                if role == "AXWebArea" {
                    guard !inside else { continue }
                    guard page == nil, let url = address(element), let title = titleOf(element) else { return nil }
                    page = Page(title: title, url: url, paragraphs: [])
                    webArea = element
                } else if role == "AXStaticText" {
                    guard inside, bounds.contains(rect), let text = value(element, kAXValueAttribute) as? String else { continue }
                    body.append(text, rect: rect, viewport: bounds, parent: parent, visit: visited, paragraph: paragraph)
                    continue
                }
            }
            let visible = raw[5] as? [AXUIElement], all = raw[6] as? [AXUIElement]
            if let children = visible ?? all {
                let para = role == "AXParagraph" || raw[1] as? String == "AXParagraph"
                // A filtered visible-child list may omit an intervening link.
                let adjacent = inside && (para || role == "AXGroup") && children.count <= 700 &&
                    (all?.elementsEqual(children, by: { CFEqual($0, $1) }) == true)
                stack += children.prefix(max(0, 700 - stack.count)).reversed().map {
                    ($0, inside || role == "AXWebArea", viewport, adjacent ? visited : nil, para)
                }
            }
        }
        let paragraphs = body.paragraphs
        guard !Task.isCancelled, let page, let webArea, !paragraphs.isEmpty,
              ScreenEyes.frontAppOnly == frontOnly, ControlAccess.allows(bundle),
              !IsSecureEventInputEnabled(), !Executor.focusedIsSecure(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let current = value(application, kAXFocusedWindowAttribute), CFEqual(current, focused),
              titleOf(webArea) == page.title, address(webArea) == page.url else { return nil }
        return Page(title: page.title, url: page.url, paragraphs: paragraphs)

        func titleOf(_ area: AXUIElement) -> String? {
            for element in [area, window] {
                if let title = value(element, kAXTitleAttribute) as? String, !clean(title).isEmpty { return clean(title) }
            }
            return nil
        }

        func address(_ area: AXUIElement) -> String? {
            for (node, key) in [(area, kAXURLAttribute), (area, kAXDocumentAttribute), (window, kAXDocumentAttribute)] {
                let raw = value(node, key)
                let string = (raw as? URL)?.absoluteString ?? raw as? String
                if let url = string?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty { return url }
            }
            return nil
        }
    }
}
