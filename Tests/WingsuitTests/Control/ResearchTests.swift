import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var passage: String { "The school cut electricity use by 35% after fitting skylights in six classrooms." }
    private var finding: String { "Six classrooms with skylights helped cut the school's electricity use by 35%." }

    private func page(_ address: String = "https://weekly.example/schools/energy?ref=private#tracking") -> Research.Page {
        Research.Page(title: "School trials new lighting", url: address, paragraphs: [passage])
    }

    private func research(_ operation: String, name: String? = nil, evidence: String? = nil,
                          fact: String? = nil, sources: [String]? = nil, event: Int? = nil) -> ActionArguments {
        var args = ActionArguments()
        args.operation = operation
        args.name = name
        args.evidence = evidence
        args.fact = fact
        args.sources = sources
        args.event = event
        return args
    }

    @Test func researchNeedsObservedArticleBodyFromTheNamedSource() {
        var job = Research()
        _ = job.apply(research("plan", sources: ["Weekly"]), page: nil, observation: 1)
        let read = research("read", name: "Weekly", evidence: passage, fact: finding)
        let rejected: [Research.Page?] = [
            nil, page("https://elsewhere.example/story"),
            page("https://weekly.example/search/education"),
            page("https://weekly.example/all?q=education"),
            page("https://weekly.example/"),
            page("https://weekly.example@elsewhere.example/story"),
            .init(title: passage, url: "https://weekly.example/news", paragraphs: [passage]),
            .init(title: "School trials new lighting", url: "https://weekly.example/news", paragraphs: [])
        ]
        for candidate in rejected {
            let result = job.apply(read, page: candidate, observation: 2)
            #expect(result.hasPrefix("Not run:"))
            #expect(job.note == nil && job.proof(for: read) == nil)
        }
        for claim in [passage, "Water prices increased in distant markets.", finding.replacingOccurrences(of: "35", with: "85")] {
            let attempt = research("read", name: "Weekly", evidence: passage, fact: claim)
            let result = job.apply(attempt, page: page(), observation: 2)
            #expect(result.hasPrefix("Not run:") && job.note == nil)
        }
    }

    @Test func researchPersistsFindingsAndCompilesOneCitedNote() throws {
        var job = Research()
        _ = job.apply(research("plan", sources: ["Weekly", "Courier", "weekly"]), page: nil, observation: 1)
        let read = research("read", name: "Weekly", evidence: passage, fact: finding)
        _ = job.apply(read, page: page(), observation: 2)
        let proof = try #require(job.proof(for: read))
        #expect(job.sources.count == 2 && job.note == nil && proof.url == "https://weekly.example/schools/energy")
        var restored = try JSONDecoder().decode(Research.self, from: JSONEncoder().encode(job))
        #expect(restored == job && restored.sources.first?.observation == 2)
        let evidence = "The city now recycles lighting savings into classroom grants for science equipment."
        let fact = "Lighting savings pay for new classroom science equipment through city grants."
        let second = research("read", name: "Courier", evidence: evidence, fact: fact)
        let article = Research.Page(title: "City announces school grants", url: "https://courier.example/grants",
                                    paragraphs: [evidence])
        _ = restored.apply(second, page: article, observation: 3)
        let note = try #require(restored.note)
        #expect(note.contains(finding) && note.contains(fact) && !note.contains(passage))
        #expect(note.contains("Weekly · School trials new lighting") && note.contains("Courier · City announces school grants"))
        #expect(note.contains(proof.url) && note.contains(article.url) && !note.contains("private"))
        #expect(!restored.hasBlocked && !restored.published)
        var offline = Research()
        _ = offline.apply(research("plan", sources: ["Weekly", "Courier"]), page: nil, observation: 1)
        _ = offline.apply(read, page: proof.page, observation: 2)
        #expect(offline == job)
    }

    @Test func researchCannotDropARequestedSourceOrRecastABlockerAsSuccess() throws {
        var job = Research()
        _ = job.apply(research("plan", sources: ["Weekly", "Courier"]), page: nil, observation: 1)
        _ = job.apply(research("read", name: "Weekly", evidence: passage, fact: finding), page: page(), observation: 2)
        _ = job.apply(research("plan", sources: ["Weekly"]), page: nil, observation: 3)
        #expect(job.sources.count == 2 && job.note == nil)
        let blocked = research("blocked", name: "Courier", evidence: "The article requires a paid subscription.")
        _ = job.apply(blocked, page: nil, observation: 4)
        let note = try #require(job.note)
        #expect(job.hasBlocked && note.contains("Couldn’t verify") && note.contains(finding))
        job.published = true
        job.ownerChanged(event: 2)
        #expect(!job.published && job.note == nil)
        let stale = job.apply(research("plan", sources: [], event: 1), page: nil, observation: 4)
        #expect(stale.hasPrefix("Not run:") && !job.retired)
        _ = job.apply(research("plan", sources: ["Courier"], event: 2), page: nil, observation: 4)
        #expect(!job.hasBlocked && job.sources.map(\.name) == ["Courier"] && job.note == nil)
        job.ownerChanged(event: 3)
        _ = job.apply(research("plan", sources: [], event: 3), page: nil, observation: 5)
        #expect(job.retired)
    }

    @Test func researchReadIssuesExplainRecoveryWithoutLeakingArticleText() throws {
        var job = Research()
        _ = job.apply(research("plan", sources: ["Weekly", "Courier"]), page: nil, observation: 1)
        let read = research("read", name: "Weekly", evidence: passage, fact: finding)
        let hidden = job.apply(read, page: nil, observation: 2)
        #expect(Research.ReadIssue.from(hidden) == .page)
        let wrong = job.apply(read, page: page("https://other.example/news"), observation: 3)
        #expect(Research.ReadIssue.from(wrong) == .publisher)
        var candidate = page()
        candidate = .init(title: candidate.title, url: candidate.url, paragraphs: ["Sensitive unrelated paragraph"])
        let absent = job.apply(read, page: candidate, observation: 4)
        #expect(Research.ReadIssue.from(absent) == .paragraph)
        let repeated = job.apply(read, page: candidate, observation: 5)
        #expect(repeated.contains("blocked") && !repeated.contains("Sensitive"))
        job = try JSONDecoder().decode(Research.self, from: JSONEncoder().encode(job))
        #expect(job.sources.first?.lastIssue == .paragraph)
        let call = ToolCall(id: "r", name: "research", arguments: Data(#"{"operation":"read"}"#.utf8))
        let detail = TaskRunner.toolActivity(call, result: ToolResult(id: "r", name: call.name, text: absent + passage),
                                             interrupted: false, marks: [])
        #expect(detail.contains("Excerpt") && !detail.contains(passage))
        _ = job.apply(read, page: page(), observation: 6)
        #expect(job.sources.first?.lastIssue == nil)
        job.markUnverifiedSources()
        let note = try #require(job.note)
        #expect(note.contains(finding) && note.contains("Courier") && note.contains("No article verified"))
        #expect(job.hasBlocked && !job.published)
    }

    @Test func researchAcceptsTypesetPunctuationButRequiresMatchingNumbers() {
        var job = Research()
        _ = job.apply(research("plan", sources: ["Daily Example"]), page: nil, observation: 1)
        let article = Research.Page(title: "Energy trial - Daily Example", url: "https://daily.example/energy",
            paragraphs: ["The school’s energy bills dropped by 35% after fitting skylights in six classrooms."])
        var read = research("read", name: "Daily Example",
                            evidence: "The school's energy bills dropped by 35% after fitting skylights in six classrooms.",
                            fact: "Six classrooms with skylights cut energy bills by 85%.")
        let unsupported = job.apply(read, page: article, observation: 2)
        #expect(Research.ReadIssue.from(unsupported) == .finding)
        read.fact = "Six classrooms with skylights cut energy bills by 35%."
        _ = job.apply(read, page: article, observation: 3)
        #expect(job.sources.first?.read == true)
    }

    @Test func researchSchemaAcceptsOnlyDeclaredInputs() {
        func accepted(_ name: String, _ json: String) -> Bool {
            TaskProgress.arguments(for: ToolCall(id: "example", name: name, arguments: Data(json.utf8))) != nil
        }
        #expect(accepted("research", #"{"operation":"plan","sources":["Weekly"]}"#))
        #expect(!accepted("research", #"{"operation":"read","url":"https://weekly.example/news"}"#))
        #expect(accepted("done", #"{"workspace":"keep"}"#) && accepted("done", #"{"workspace":"finished"}"#))
        #expect(!accepted("done", #"{"workspace":"close"}"#))
    }
}
