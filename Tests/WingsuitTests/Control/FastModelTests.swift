import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var fixtureMain: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
    }

    private func fixtureCloud(_ provider: ProviderKind, _ model: String) -> ModelChoice {
        ModelChoice(provider: provider, baseURL: provider.baseURL, model: model, source: provider.name)
    }

    @Test func fastPickerNeverReattachesOrRetestsMain() throws {
        let suite = "Wingsuit.Pairing." + UUID().uuidString
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let main = fixtureMain
        main.save(to: defaults)
        let picker = AttachModel()
        let server = LocalServer(name: "Ollama", baseURL: LocalServer.ollamaURL,
                                 models: ["tiny", "example-draft", "helper"])
        picker.servers = [server]
        picker.onAttached = { _ in Issue.record("Main was replaced") }
        picker.choose(server)
        #expect(FastModel.options(on: server, for: main) == ["tiny", "helper"])
        picker.canApply = { false }
        picker.finish(fastFor: main, defaults: defaults)
        #expect(picker.problem != nil && FastModel.selected(for: main, defaults: defaults) == nil)
        picker.canApply = { true }
        picker.selected = "example-draft"
        picker.finish(fastFor: main, defaults: defaults)
        #expect(picker.problem != nil && FastModel.selected(for: main, defaults: defaults) == nil)
        picker.selected = "tiny"
        picker.finish(fastFor: main, defaults: defaults)
        let saved = try #require(FastModel.selected(for: main, defaults: defaults))
        #expect(saved.source == "Ollama" && saved.model == "tiny")
        #expect(picker.testingModel == nil && picker.problem == nil)
        #expect(ModelChoice.load(from: defaults) == main)
    }

    @Test func fastSelectionFollowsItsMainAndKeepsLegacyIDsLocal() throws {
        let suite = "Wingsuit.FastFixture.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let main = fixtureMain
        let other = fixtureCloud(.anthropic, main.model)
        let fast = fixtureCloud(.openai, "helper")
        main.save(to: defaults)
        #expect(FastModel.selected(for: main, defaults: defaults) == nil)
        #expect(FastModel.save(fast, for: main, defaults: defaults))
        #expect(ModelChoice.load(from: defaults) == main)
        #expect(FastModel.selected(for: main, defaults: defaults) == fast)
        #expect(FastModel.selected(for: other, defaults: defaults) == nil)
        #expect(!FastModel.save(main, for: main, defaults: defaults))
        #expect(FastModel.selected(for: main, defaults: defaults) == fast)

        defaults.set("helper", forKey: LocalDriver.preference(for: other))
        var legacy = main
        legacy.model = "helper"
        #expect(FastModel.selected(for: other, defaults: defaults) == legacy)
        #expect(FastModel.save(nil, for: main, defaults: defaults))
        #expect(FastModel.selected(for: main, defaults: defaults) == nil)
        #expect(FastModel.selected(for: other, defaults: defaults) == legacy)

        var invalid = fast
        invalid.baseURL = ProviderKind.gemini.baseURL
        defaults.set(try JSONEncoder().encode(invalid), forKey: LocalDriver.preference(for: other))
        #expect(FastModel.selected(for: other, defaults: defaults) == nil)
    }

    @Test func fastCredentialsAndMemoryChecksBelongToTheSelectedServer() throws {
        let main = fixtureMain
        var small = main
        small.model = "helper"
        let ollama = ModelChoice(provider: .local, baseURL: LocalServer.ollamaURL, model: "helper", source: "Ollama")
        let cloud = fixtureCloud(.gemini, "helper")
        let noKeys: (ProviderKind) -> String? = { _ in
            Issue.record("Local and invalid destinations must never request a credential.")
            return nil
        }
        let same = try #require(FastModel(planner: main, choice: small, keyFor: noKeys))
        #expect(same.localPair && same.localHost == main)
        let other = try #require(FastModel(planner: main, choice: ollama, keyFor: noKeys))
        #expect(other.localPair && other.localHost?.baseURL == ollama.baseURL)
        #expect(other.localHost?.model == "")
        let mixed = try #require(FastModel(planner: cloud, choice: small, keyFor: noKeys))
        #expect(!mixed.localPair && mixed.localHost?.model == "")
        #expect(mixed.client(tools: ["click"]).key == nil)
        var invalid = cloud
        invalid.baseURL = ProviderKind.openai.baseURL
        #expect(FastModel(planner: main, choice: invalid, keyFor: noKeys) == nil)
        #expect(FastModel(planner: main, choice: cloud, keyFor: { _ in "" }) == nil)
    }

    /// The runner uses synthetic pictures, a preview executor and in-memory streams.
    /// A missing Fast credential must never fall back to the Main provider's key.
    @Test(arguments: [true, false], [true, false])
    func cloudFastHandoff(_ hasKey: Bool, _ cloudMain: Bool) async throws {
        let screen = try #require(NSScreen.screens.first)
        let main = cloudMain ? fixtureCloud(.anthropic, "planner") : fixtureMain
        let mainKey = cloudMain ? "synthetic-main-key" : nil
        let fast = fixtureCloud(.openai, "helper")
        let file = Project.scratch("cloud-fast").appending(path: "history.md")
        let f = ControlSelfTest.fixture(historyFile: file)
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.settle = { _ in }
        runner.marks = { _ in [] }
        runner.driverModel = { planner in
            #expect(planner == main)
            return fast
        }
        runner.driverKey = { provider in
            #expect(provider == fast.provider)
            return hasKey ? "synthetic-fast-key" : nil
        }
        runner.driverAvailable = { pair in
            #expect(hasKey && pair.choice == fast && !pair.localPair && pair.localHost == nil)
            return true
        }
        var used: [ModelChoice] = []
        runner.nextStep = { client, _, turns, _, _ in
            used.append(client.choice)
            if client.choice == fast {
                #expect(client.key == "synthetic-fast-key" && client.webSearch == false)
                #expect(client.allowedTools == ["open_app", "done"])
                #expect(turns.count == 1 && !turns.contains(where: \.hasImage))
            } else {
                #expect(client.choice == main && client.key == mainKey)
                #expect(client.allowedTools == nil && turns.contains(where: \.hasImage))
            }
            return AsyncThrowingStream { output in
                if client.choice == fast {
                    let call = ToolCall(id: "first", name: "open_app", arguments: Data(#"{"name":"Safari"}"#.utf8))
                    output.yield(.callClosed(call))
                    output.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                } else {
                    output.yield(.finished(AgentReply(text: "Checked.", calls: [], anthropicContent: nil)))
                }
                output.finish()
            }
        }
        let problem: String? = await withCheckedContinuation { done in
            runner.onEnd = { done.resume(returning: $0) }
            runner.run("Open Safari", choice: main, key: mainKey, screen: screen)
        }
        #expect(problem == nil)
        #expect(used == (hasKey ? [fast, main] : [main]))
        let timeline = try #require(f.history.sections().first).entries.compactMap(\.modelStep)
        #expect(timeline.filter { $0.role == .driver }.map(\.source) == (hasKey ? [fast.source, fast.source] : []))
        #expect(timeline.last?.source == main.source)
        #expect(timeline.compactMap(\.tool) == (hasKey ? ["open_app"] : []))
        let log = try String(contentsOf: file, encoding: .utf8)
        #expect(!log.contains("synthetic-fast-key") && !log.contains("synthetic-main-key"))
    }
}
