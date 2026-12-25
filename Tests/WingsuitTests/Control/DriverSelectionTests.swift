import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func fitDriverAlongsidePlanner() throws {
        let cloud = ModelChoice(provider: .anthropic, baseURL: ProviderKind.anthropic.baseURL,
                                model: "main", source: ProviderKind.anthropic.name)
        let host = try #require(LocalDriver.host(for: cloud))
        #expect(host.isConfigured && host.provider.onDevice && host.baseURL == "http://127.0.0.1:1234/v1")
        var local = host
        local.model = "planner"
        func model(_ id: String, _ size: Int64, loaded: [String] = []) -> LMStudio.Model {
            .init(key: id, name: id, bytes: size, kind: "llm", vision: false, tools: true, loaded: loaded)
        }
        let small = model("small", 1_800_000_000)
        let big = model("planner", 32_000_000_000, loaded: ["planner"])
        let other = model("other", 17_000_000_000, loaded: ["other"])
        let inventory = [small, big, other, model("mystery", 0), model("limit", 8_000_000_000)]
        let server = LocalServer(name: local.source, baseURL: local.baseURL, models: inventory.map(\.key),
                                 info: Dictionary(uniqueKeysWithValues: inventory.map { ($0.key, $0) }))
        #expect(LocalDriver.smallOptions(for: host, in: [server]).map(\.id) == ["small"])
        func paused(_ host: ModelChoice, _ models: [LMStudio.Model], driver: String = "small", gb: UInt64 = 48) -> Bool {
            LocalDriver.holdReason(host: host, driver: driver, models: models, memory: gb << 30) != nil
        }
        #expect(!paused(local, [small, big]))
        #expect(paused(local, [small, big], gb: 32))
        #expect(paused(local, inventory))
        #expect(paused(host, inventory))
        #expect(paused(host, [model("small", 0)]))
        #expect(paused(host, [big], driver: "planner"))
        #expect(!paused(host, [small], gb: 8))
        #expect(paused(local, [small]))
        #expect(!LocalDriver.eligible(String(repeating: "a", count: 513)))
    }

}
