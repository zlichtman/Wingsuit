import Foundation
@testable import Wingsuit

/// For the LM Studio test (ModelChecks.lmStudio): runs the "get LM Studio ready" step
/// (`LMStudio.ready`) and the model list against a stand-in LM Studio (Scripts/mock-lmstudio.py),
/// with a stand-in for its command-line tool. The real LM Studio is never reached: the stand-in
/// tool replaces the real one for the whole run.
@MainActor
enum LMStudioSelfTest {
    static func run(baseURL: String, tool: URL) async {
        LMStudio.toolOverride = tool
        let root = LMStudio.root(of: baseURL)
        func check(_ name: String, _ passed: Bool) { WingsuitTests.check("LM Studio \(name)", passed) }

        func post(_ path: String, _ body: [String: Any]) async {
            guard let url = URL(string: root + path) else { return }
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            _ = try? await ModelClient.send(request)
        }
        func scenario(_ body: [String: Any]) async { await post("/stub/scenario", body) }
        struct State { var starts = 0; var loads: [[String]] = []; var unloads: [String] = [] }
        func state() async -> State {
            guard let url = URL(string: root + "/stub/state"),
                  let (data, _) = try? await ModelClient.send(URLRequest(url: url, timeoutInterval: 5)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return State() }
            return State(starts: object["starts"] as? Int ?? -1, loads: object["loads"] as? [[String]] ?? [],
                         unloads: object["unloads"] as? [String] ?? [])
        }
        func ready(_ model: String, lines: (@MainActor (String?) -> Void)? = nil) async -> Result<String?, Error> {
            do {
                return .success(try await LMStudio.ready(model: model, baseURL: baseURL, onLine: lines ?? { _ in }))
            } catch { return .failure(error) }
        }
        let vision = "sample/vision-24b"

        // Closed LM Studio: started, then the model loaded with Wingsuit's settings, the lines shown.
        await scenario(["down": true, "loaded": [String](), "load_seconds": 0.4])
        var lines: [String?] = []
        let first = await ready(vision) { lines.append($0) }
        var now = await state()
        check("starts when closed and loads the model", (try? first.get())?.contains("loaded Sample Vision 24B") == true
              && now.starts == 1 && now.loads.count == 1)
        check("shows the starting and loading lines", lines.contains("Starting LM Studio")
              && lines.contains("Loading Sample Vision 24B (18 GB)") && lines.last == .some(nil))
        let arguments = now.loads.first ?? []
        check("loads with Wingsuit's settings", arguments.starts(with: ["load", vision, "--yes"])
              && arguments.contains("16384") && arguments.contains("--parallel") && arguments.contains("--ttl"))

        // Loaded already: used as it is, never loaded again.
        let again = await ready(vision)
        now = await state()
        // Matched exactly: `try?` would turn a failure into the same nil as "ready already".
        let readyAsIs = { if case .success(nil) = again { true } else { false } }()
        check("uses a loaded model as it is", readyAsIs && now.loads.count == 1)

        // Two callers at once (the warm-up and a task): one load.
        await scenario(["loaded": [String](), "load_seconds": 0.6])
        async let one = ready(vision)
        async let two = ready(vision)
        let both = await [one, two]
        now = await state()
        check("two callers share one load", both.allSatisfy { (try? $0.get()) != nil } && now.loads.count == 1)

        // Picking a model shows the sight line just before the load starts: the loading line goes
        // over it, and it comes back when the model is loaded.
        await scenario(["loaded": [String](), "load_seconds": 0.4])
        let bar = CapsuleModel()
        let barLine = LMStudioBarLine()
        let sight = "Pictures of your screen stay on this Mac."
        bar.notice = sight
        barLine.sight = sight
        var shown: [String?] = []
        _ = await ready(vision) { line in
            barLine.show(line, on: bar, asking: false)
            shown.append(bar.notice)
        }
        check("the loading line shows over the sight line, which comes back after",
              shown.contains("Loading Sample Vision 24B (18 GB)") && bar.notice == sight)

        // No room: the reason names the model in the way (not a small embedding model, which
        // takes no real room), and nothing is unloaded.
        await scenario(["loaded": ["sample-mini-mlx", "text-embedding-sample-v1"], "load": "memory"])
        let full = await ready(vision)
        now = await state()
        if case .failure(LMStudio.Problem.noMemory(let name, let inTheWay)) = full {
            check("a failed load is a failure that names the model in the way", name == "Sample Vision 24B"
                  && inTheWay.map(\.name) == ["Sample Mini"] && now.unloads.isEmpty)
        } else {
            check("a failed load is a failure that names the model in the way", false)
        }

        // The tool says it loaded, but LM Studio's list does not: not a success.
        await scenario(["load": "silent"])
        if case .failure(LMStudio.Problem.failed(_, let detail)) = await ready(vision) {
            check("a load that didn't happen is a failure", detail.contains("isn\u{2019}t loaded"))
        } else {
            check("a load that didn't happen is a failure", false)
        }

        // The helper model and unknown models are refused before anything is loaded.
        await scenario([:])
        let helper = await ready("sample-vision-24b-draft")
        let text = await ready("sample-text-4b")
        let unknown = await ready("no-such-model")
        now = await state()
        check("refuses the draft helper", { if case .failure(LMStudio.Problem.unsuitable) = helper { true } else { false } }())
        check("accepts a model that can't see pictures (it works from the controls list)", { if case .success = text { true } else { false } }())
        // The only load is the text-only model, which is accepted now; neither refusal loads anything.
        check("says when a model is missing", { if case .failure(LMStudio.Problem.notFound) = unknown { true } else { false } }()
              && now.loads.allSatisfy { $0.contains("sample-text-4b") })

        // Stop ends the wait at once; the load goes on, and the next ask finds it loaded.
        await scenario(["load_seconds": 1.5])
        let began = Date()
        let waiting = Task { await ready(vision) }
        try? await Task.sleep(for: .milliseconds(300))
        waiting.cancel()
        let stopped = await waiting.value
        let took = Date().timeIntervalSince(began)
        check("Stop ends the wait at once", { if case .failure(let error) = stopped { error is CancellationError } else { false } }()
              && took < 0.8)
        let after = await ready(vision)
        now = await state()
        check("the load carries on after Stop", (try? after.get()) != nil && now.loads.count == 1)

        // Unloading happens only when asked, and is checked.
        await scenario(["loaded": ["sample-mini-mlx"]])
        let mini = (try? await LMStudio.models(baseURL: baseURL))?.first { $0.key == "sample-mini-mlx" }
        var unloaded = false
        if let mini { unloaded = await LMStudio.unload(mini, baseURL: baseURL) }
        now = await state()
        check("unloads only the model asked for", unloaded && now.unloads == ["sample-mini-mlx"])

        // The picker's list: every chat model that uses tools, loaded first.
        await scenario(["loaded": ["sample-mini-mlx"]])
        let found = await LocalServer.discover([("LM Studio", baseURL)])
        check("lists every chat model that uses tools", found.first?.models ==
              ["sample-mini-mlx", "sample-vision-24b-extended", vision, "sample-mini-extended", "sample-text-4b"]
              && found.first?.info[vision]?.sizeText == "18 GB" && found.first?.running == true)
        await scenario(["down": true])
        let closed = await LocalServer.discover([("LM Studio", baseURL)])
        now = await state()
        check("a closed LM Studio is listed as not running, and not started", closed.first?.running == false
              && closed.first?.models.isEmpty == true && now.starts == 0)

        // Ollama: models it says use tools; a model it says nothing about stays.
        await scenario(["ollama": ["llava:13b": ["completion", "vision"], "qwen2.5vl:7b": ["completion", "vision", "tools"],
                                   "llama3:8b": ["completion", "tools"], "mystery:1b": NSNull()]])
        let ollama = await LocalServer.discover([("Ollama", baseURL)])
        check("Ollama lists the models that use tools", ollama.first?.models.sorted() == ["llama3:8b", "mystery:1b", "qwen2.5vl:7b"])

        // No tool and nothing answering: says so instead of waiting.
        await scenario(["down": true])
        LMStudio.toolOverride = URL(fileURLWithPath: "/nonexistent/lms")
        let missing = await ready(vision)
        check("says when LM Studio can't be started", { if case .failure(LMStudio.Problem.notInstalled) = missing { true } else { false } }())
        LMStudio.toolOverride = tool
        print("ended: LM Studio self-test")
    }
}
