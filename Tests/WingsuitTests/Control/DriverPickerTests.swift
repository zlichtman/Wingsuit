import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func driverPickerKeepsServerOrderWithoutSizesAndRefusesDraftHelpers() {
        let planner = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:11434/v1",
                                  model: "main", source: "Ollama")
        var server = LocalServer(name: planner.source, baseURL: planner.baseURL,
                                 models: ["zz", "example-draft", "aa", "sample/DFlash2:latest", "bb"])
        #expect(LocalDriver.candidates(for: planner, in: [server]) == ["zz", "aa", "bb"])
        #expect(LocalDriver(planner: planner, model: "sample/DFlash2:latest", request: "Open Notes",
                            pointing: false, marks: []) == nil)
        server.running = false
        #expect(LocalDriver.candidates(for: planner, in: [server]).isEmpty)
    }
}
