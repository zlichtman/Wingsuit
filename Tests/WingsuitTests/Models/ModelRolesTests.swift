import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func modelRolesSeparateConfiguredFromUsed() {
        let main = ModelChoice(provider: .anthropic, baseURL: ProviderKind.anthropic.baseURL,
                               model: "planner", source: ProviderKind.anthropic.name)
        let recent = ModelUsage(main: "planner", fast: "tiny")
        let result = ModelQuestion.roles.reply(choice: main, driver: FastModel.local("next", for: main), last: recent, inventory: nil)
        #expect(result.contains("Fast · tiny"))
        #expect(result.contains("next helps with navigation and checks"))
        #expect(ModelUsage(local: true).summary?.contains("without a model") == true)
        #expect(ModelUsage().summary == nil)
        let tiny = LMStudio.Model(key: "tiny", name: "tiny", bytes: 1_200_000_000,
                                  kind: "llm", vision: false, tools: true, loaded: ["a", "b"])
        var other = tiny
        other.key = "other"
        other.loaded = []
        let loaded = ModelQuestion.loaded.reply(choice: main, driver: nil, last: recent, inventory: [tiny, other])
        #expect(loaded.contains("tiny · 1.2 GB × 2") && !loaded.contains("other"))
        #expect(LMStudio.capacity(for: ["tiny", "other"], models: [tiny, other])?.bytes == 3_600_000_000)
        #expect(LMStudio.capacity(for: ["absent"], models: [tiny]) == nil)
        #expect(LMStudio.capacity(for: ["tiny"], models: [tiny], memory: 8 << 30)?.fits == false)
        #expect(LMStudio.validIdentifier("organization/model-q4:1"))
        #expect(!LMStudio.validIdentifier("--all"))
        #expect(!LMStudio.validIdentifier("x\ny"))
        #expect(Tuning.lmStudioIdleUnload == 300)
    }
}
