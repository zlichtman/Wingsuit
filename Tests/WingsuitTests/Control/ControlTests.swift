import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks {
    /// The task loop, the executor and the canvas, with nothing performed on the
    /// Mac.
    @Suite @MainActor struct ControlChecks {
        init() { _ = NSApplication.shared }

        /// One task against the stand-in model server in each wire format. The server checks
        /// every request Wingsuit sends, and prints PROBLEM for each thing it finds wrong.
        @Test(arguments: [ProviderKind.anthropic, .local])
        func standInTask(_ provider: ProviderKind) async throws {
            let folder = Project.scratch("control-\(provider.rawValue)")
            let server = try StandIn("mock-model-server.py", in: folder) { ["\($0)", "20"] }
            await ControlSelfTest.runTask(provider: provider, baseURL: "http://127.0.0.1:\(server.port)/v1",
                                          historyFile: folder.appending(path: "history.md"))
            server.stop()
            let problems = server.output.split(separator: "\n").filter { $0.hasPrefix("PROBLEM") }
            for problem in problems { print(problem) }
            check("the stand-in server found nothing wrong in the \(provider.rawValue) requests", problems.isEmpty)

            // Each step's timings, one JSON line each, beside the History file (N2).
            let log = StepLog(besideHistory: folder.appending(path: "history.md"))
            let lines = ((try? String(contentsOf: log.file, encoding: .utf8)) ?? "").split(separator: "\n")
            let keys = lines.map { line in
                Set(((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?.keys.map { $0 } ?? [])
            }
            let records = log.read()
            check("the \(provider.rawValue) task wrote steps.jsonl, every field on every line",
                  !lines.isEmpty && records.count == lines.count && keys.allSatisfy { $0 == Set(StepRecord.fields) }
                    && Set(records.map(\.task)).count == 1 && records.map(\.step) == Array(1...records.count)
                    && records.allSatisfy { $0.provider == provider.rawValue && $0.replyEnded != nil }
                    && (records.first?.pictureBytes ?? 0) > 0)
            let table = StepTable.render(records)
            print(table)
            check("the table of seconds per step has a row for the \(provider.rawValue) model",
                  table.contains("\(provider.rawValue) \(records.first?.model ?? "?")"))

            for file in [folder.appending(path: "history.md"), log.file] {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
            }

            // Clearing History (Settings, Clear Chats) deletes the step timings too.
            let history = History(file: folder.appending(path: "history.md"))
            check("clearing the \(provider.rawValue) History deletes History and steps.jsonl",
                  history.clear() && !FileManager.default.fileExists(atPath: history.file.path)
                    && !FileManager.default.fileExists(atPath: log.file.path))
        }

        @Test func overlays() {
            OverlayChart.check()
            OverlayMarkup.check()
        }

        @Test func editors() { EditorChecks.run() }

        @Test func taskFlow() async { await TaskFlowChecks.run() }

        @Test func steps() async {
            let fixture = ControlSelfTest.fixture(historyFile: Project.scratch("steps").appending(path: "history.md"))
            await StepChecks.run(executor: fixture.executor)
        }

        @Test func basicTasks() async {
            let fixture = ControlSelfTest.fixture(historyFile: Project.scratch("basic").appending(path: "history.md"))
            await BasicTaskChecks.run(executor: fixture.executor)
        }

        @Test func multiPart() async { await MultiPartChecks.run() }

        @Test func ownSettings() async { await OwnSettingsChecks.run() }

        @Test func stop() async { await ControlSelfTest.checkStop() }

        @Test func safetyRules() async {
            let fixture = ControlSelfTest.fixture(historyFile: Project.scratch("safety").appending(path: "history.md"))
            await ControlSelfTest.checkSafetyRules(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        }
    }
}
