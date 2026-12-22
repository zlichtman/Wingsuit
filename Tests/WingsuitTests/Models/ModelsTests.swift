import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks {
    /// Requests, streamed replies, model lists, the model test and LM Studio.
    @Suite @MainActor struct ModelChecks {
        init() { _ = NSApplication.shared }

        @Test func wire() { ControlSelfTest.checkWire() }

        @Test func modelCheck() async { await ModelCheck.check() }

        @Test func modelLists() { ModelListChecks.run() }

        @Test func savedDestinations() throws {
            let suite = "Wingsuit.ModelFixture.\(UUID().uuidString)"
            let defaults = try #require(FixtureDefaults.suite(suite))
            defer { FixtureDefaults.remove(defaults, suite: suite) }
            for provider in ProviderKind.allCases where provider.needsKey {
                let choice = ModelChoice(provider: provider, baseURL: provider.baseURL, model: "sample", source: provider.name)
                choice.save(to: defaults)
                #expect(ModelChoice.load(from: defaults) == choice)
            }
            for server in LocalServer.known {
                let choice = ModelChoice(provider: .local, baseURL: server.baseURL, model: "sample", source: server.name)
                choice.save(to: defaults)
                #expect(ModelChoice.load(from: defaults) == choice)
            }
            for (provider, url) in [(ProviderKind.anthropic, ProviderKind.openai.baseURL),
                                    (.anthropic, "http://127.0.0.1:1234/v1"),
                                    (.local, "http://127.0.0.1:5678/v1"),
                                    (.local, "https://example.invalid/v1")] {
                let choice = ModelChoice(provider: provider, baseURL: url, model: "sample",
                                         source: provider.onDevice ? "LM Studio" : provider.name)
                defaults.set(try JSONEncoder().encode(choice), forKey: "attachedModel")
                #expect(ModelChoice.load(from: defaults) == nil)
            }
        }

        @Test func localPromptTimeouts() throws {
            #expect(ModelClient.session.configuration.timeoutIntervalForRequest == 600)
            for provider in ProviderKind.allCases {
                let base = provider.onDevice ? "http://127.0.0.1:1234/v1" : provider.baseURL
                let choice = ModelChoice(provider: provider, baseURL: base, model: "sample", source: provider.name)
                let client = ModelClient(choice: choice, key: "dummy")
                let step = try client.stepRequest(system: "sample", turns: [], webSearch: false, maxTokens: nil)
                let chat = try client.makeRequest(system: "sample", messages: [])
                let expected: TimeInterval = provider.onDevice ? 600 : 120
                #expect(step.timeoutInterval == expected && chat.timeoutInterval == expected)
            }
        }

        @Test func modelRequestOrigins() throws {
            for (provider, url) in [(ProviderKind.anthropic, "https://api.anthropic.com.invalid/v1"),
                                    (.anthropic, "http://127.0.0.1:1234/v1"),
                                    (.gemini, ProviderKind.openai.baseURL),
                                    (.local, "http://127.0.0.1:1234@example.invalid/v1"),
                                    (.local, "http://127.0.0.1:1234/v1?query"),
                                    (.local, "https://example.invalid/v1")] {
                let choice = ModelChoice(provider: provider, baseURL: url, model: "sample", source: provider.name)
                let client = ModelClient(choice: choice, key: "dummy")
                let chat = try? client.makeRequest(system: "sample", messages: [])
                let step = try? client.stepRequest(system: "sample", turns: [], webSearch: false, maxTokens: nil)
                #expect(chat == nil && step == nil)
            }
            let local = try ModelClient.request(provider: .local, baseURL: "http://127.0.0.1:1234/v1",
                                                key: "dummy", path: "/models", timeout: 1)
            #expect(local.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(local.value(forHTTPHeaderField: "x-api-key") == nil)
        }

        @Test func modelRedirects() async throws {
            let session = ModelClient.session
            let policy = try #require(session.delegate as? ModelClient.NoRedirects)
            let from = try #require(URL(string: "http://127.0.0.1:1234/v1/chat/completions"))
            let to = try #require(URL(string: "https://example.invalid/receive"))
            let task = session.dataTask(with: from) // Suspended throughout. No traffic.
            defer { task.cancel() }
            for status in [301, 302, 307, 308] {
                let response = try #require(HTTPURLResponse(url: from, statusCode: status, httpVersion: nil,
                                                            headerFields: ["Location": to.absoluteString]))
                let next: URLRequest? = await withCheckedContinuation { continuation in
                    policy.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                      newRequest: URLRequest(url: to)) { continuation.resume(returning: $0) }
                }
                #expect(next == nil)
            }
        }

        @Test func streams() {
            AgentStreamChecks.run { name, ok in check(name, ok) }
        }

        /// "Get LM Studio ready" and the model list, against the stand-in LM Studio and a stand-in
        /// for its `lms` tool. The real LM Studio is never used: nothing is started, loaded or
        /// unloaded there.
        @Test func lmStudio() async throws {
            let folder = Project.scratch("lmstudio")
            let server = try StandIn("mock-lmstudio.py", in: folder) { ["serve", "\($0)", "60"] }
            defer { server.stop() }
            // What Wingsuit runs in place of ~/.lmstudio/bin/lms.
            let tool = folder.appending(path: "lms")
            let script = Project.scripts.appending(path: "mock-lmstudio.py").path
            try "#!/bin/zsh\nexec python3 -I \"\(script)\" lms \(server.port) \"$@\"\n".write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            await LMStudioSelfTest.run(baseURL: "http://127.0.0.1:\(server.port)/v1", tool: tool)
        }
    }
}
