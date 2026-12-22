import AppKit
import WingsuitKernel
@testable import Wingsuit

/// Checks for the `wingsuit_settings` tool: the allow-list and nothing else, values the model
/// may phrase loosely, a change told to the owner in one line and written in History, the live
/// wiring through Settings' own handlers, and a scripted "switch to the winged mic" that finishes
/// in one step. Nothing here writes any of Wingsuit's real settings: the values live in memory,
/// and the live wiring is checked through stand-in handlers.
@MainActor
enum OwnSettingsChecks {
    static func run() async {
        func check(_ name: String, _ ok: Bool) { WingsuitTests.check(name, ok) }

        let suite = "Wingsuit.ControlFixture.\(UUID().uuidString)"
        guard let defaults = FixtureDefaults.suite(suite) else { check("fixture defaults", false); return }
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        check("new installs use active control without writing a preference",
              SettingsModel(defaults: defaults).control == .active && defaults.object(forKey: "controlSetting") == nil)
        defaults.set("on", forKey: "controlSetting")
        check("existing On users keep active control", ControlGate.savedSetting(in: defaults) == .active)
        defaults.set("invalid", forKey: "controlSetting")
        check("unknown control settings default to Practice", ControlGate.savedSetting(in: defaults) == .practice)
        defaults.set(true, forKey: "controlSetting")
        check("malformed control settings default to Practice", ControlGate.savedSetting(in: defaults) == .practice)
        for mode in ControlSetting.allCases {
            defaults.set(mode.rawValue, forKey: "controlSetting")
            check("explicit \(mode.rawValue) mode is preserved", SettingsModel(defaults: defaults).control == mode)
        }
        check("only appearance, placement, reply settings are available to the model",
              OwnSetting.allCases.map(\.rawValue) == ["composer_style", "opens_at", "spoken_replies", "position"])
        check("the composer can be moved to a named place, and a plain word names one",
              OwnSetting.position.choice(for: "right") == "top right" && OwnSetting.position.choice(for: "bottom_left") == "bottom left")
        check("the composer styles are the three Settings offers",
              OwnSetting.composerStyle.choices == ["winged bar", "notch", "winged mic"])
        check("values are read loosely (winged_mic, centre, yes, Remember last position)",
              OwnSetting.composerStyle.choice(for: "Winged_Mic") == "winged mic"
                && OwnSetting.opensAt.choice(for: "centre") == "center below the notch"
                && OwnSetting.spokenReplies.choice(for: "yes") == "on"
                && OwnSetting.opensAt.choice(for: "Remember last position") == "last position"
                && OwnSetting.spokenReplies.choice(for: "loud") == nil)

        let log = FileManager.default.temporaryDirectory.appendingPathComponent("Wingsuit-settings-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: log) }
        let history = History(file: log)
        var values: [OwnSetting: String] = [.composerStyle: "winged bar", .opensAt: "last position",
                                            .spokenReplies: "off", .position: "top center"]
        var told: [String] = []
        var writes = 0
        var stuck = false
        let own = OwnSettings(read: { values[$0] ?? "" }, write: { setting, choice in
            writes += 1
            if !stuck { values[setting] = choice }
        }, tell: { told.append($0) })

        let listed = own.perform(setting: nil, value: nil, history: history, practice: true)
        check("with no setting, every setting and its value are listed (\(listed))",
              !listed.contains("listen_on_open") && OwnSetting.allCases.allSatisfy { listed.contains("\($0.rawValue) is \(values[$0] ?? "?")") })
        check("automatic listening is owner-only even with control on",
              own.perform(setting: "listen_on_open", value: "on", history: history, practice: false).hasPrefix("Not done:")
                && own.perform(setting: "Listen On Open", value: "off", history: history, practice: false).hasPrefix("Not done:")
                && writes == 0 && told.isEmpty)
        for setting in OwnSetting.allCases {
            let choice = setting.choices.first { $0 != values[setting] }
            let result = own.perform(setting: setting.rawValue, value: choice, history: history, practice: true)
            check("Practice leaves \(setting.rawValue) unchanged",
                  result.contains("Practice") && !OwnSettings.settles(result) && writes == 0 && told.isEmpty)
        }
        check("a setting alone is read with its choices",
              own.perform(setting: "composer_style", value: nil, history: history, practice: false).contains("winged bar (choices: winged bar, notch, winged mic)"))
        let changed = own.perform(setting: "composer_style", value: "winged_mic", history: history, practice: false)
        check("a change is made and the model told so (\(changed))",
              changed.hasPrefix("Changed composer_style from winged bar to winged mic") && values[.composerStyle] == "winged mic")
        check("the owner sees one line saying what changed (\(told))", told == ["Composer: Mic."])
        let written = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        check("History records the change", written.contains("setting changed by the model: composer winged bar -> winged mic"))
        told = []
        writes = 0
        check("asking for the value it already has changes nothing and tells no one",
              own.perform(setting: "composer_style", value: "winged mic", history: history, practice: false).contains("already") && writes == 0 && told.isEmpty)
        let refused = own.perform(setting: "model", value: "claude-opus-5-5", history: history, practice: false)
        check("anything else (a model, a key, a permission) is refused and left to the owner's Settings (\(refused))",
              refused.hasPrefix("Not done:") && refused.contains("Settings") && writes == 0 && told.isEmpty)
        check("a value the setting does not take is refused",
              own.perform(setting: "spoken_replies", value: "loud", history: history, practice: false).hasPrefix("Not done:") && writes == 0)
        check("the other settings change the same way",
              own.perform(setting: "opens_at", value: "centre", history: history, practice: false).hasPrefix("Changed")
                && values[.opensAt] == "center below the notch"
                && told == ["Position: Below Notch."])
        check("a desktop task cannot switch searches away from the visible browser",
              own.perform(setting: "search_place", value: "built in", history: history, practice: false).hasPrefix("Not done:"))
        // Only a change (or one already in place) may end the request in the same reply as done.
        func finishes(_ result: String) -> Bool {
            TaskProgress.canFinish([ToolResult(id: "s", name: "wingsuit_settings", text: result),
                                    ToolResult(id: "d", name: "done", text: "Finished.")])
        }
        check("a change, or one already in place, may end the request with done in the same reply",
              finishes(own.perform(setting: "spoken_replies", value: "on", history: history, practice: false))
                && finishes(own.perform(setting: "spoken_replies", value: "on", history: history, practice: false)))
        check("a read, a listing or a refusal goes back to the model before it may finish",
              !finishes(own.perform(setting: "spoken_replies", value: nil, history: history, practice: false))
                && !finishes(own.perform(setting: nil, value: nil, history: history, practice: false))
                && !finishes(own.perform(setting: "model", value: "x", history: history, practice: false)))
        let claude = ModelChoice(provider: .anthropic, baseURL: "http://127.0.0.1", model: "claude-opus-5-5", source: "fixture")
        var frozen = ModelClient(choice: claude, key: "test")
        frozen.webSearch = true
        let offeredOn = frozen.searchesThisStep(allowed: true) && !frozen.searchesThisStep(allowed: false)
        frozen.webSearch = false
        check("every step of a task offers built-in search as decided when it began, whatever the setting says later",
              offeredOn && !frozen.searchesThisStep(allowed: true)
                && ModelClient.searchesOnItsOwn(claude)
                && !ModelClient.searchesOnItsOwn(ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "qwen", source: "fixture")))
        stuck = true
        told = []
        let notTaken = own.perform(setting: "composer_style", value: "notch", history: history, practice: false)
        check("a change that does not take is reported, not claimed (\(notTaken))",
              notTaken.hasPrefix("Not done:") && told.last == "Composer is still winged mic."
                && ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("problem: setting not changed"))
        stuck = false

        // The live wiring: the same handlers Settings' controls call. Stand-ins record the calls,
        // so nothing of the owner's changes.
        let settings = SettingsModel(defaults: defaults)
        var style: ComposerStyle?
        var centered: Bool?
        settings.onStyle = { style = $0 }
        settings.onCenter = { centered = $0 }
        let live = OwnSettings.live(settings) { _ in }
        live.write(.composerStyle, "winged mic")
        live.write(.opensAt, "center below the notch")
        let centeredFirst = centered
        live.write(.opensAt, "last position")
        check("the live composer style and position go through Settings' own handlers",
              style == .mic && centeredFirst == true && centered == false)
        check("the live values read are among each setting's choices",
              OwnSetting.allCases.allSatisfy { $0.choices.contains(live.read($0)) })

        // The tool, as the model sees it, and its instructions.
        let tool = AgentTools.all.first { $0.name == "wingsuit_settings" }
        let properties = tool?.schema["properties"] as? [String: Any]
        let names = (properties?["setting"] as? [String: Any])?["enum"] as? [String]
        check("the tool offers exactly the allowed settings", names == OwnSetting.allCases.map(\.rawValue) + ["window"]
              && tool?.description.contains("listen_on_open") == false)
        func arguments(_ json: String) -> ActionArguments? {
            TaskProgress.arguments(for: ToolCall(id: "x", name: "wingsuit_settings", arguments: Data(json.utf8)))
        }
        check("its calls are read, with or without arguments, and nothing else is taken",
              arguments(#"{"setting":"composer_style","value":"winged mic"}"#)?.value == "winged mic"
                && arguments("{}") != nil && arguments(#"{"model":"x"}"#) == nil)
        await checkTask(values: { values }, own: own, told: { told })
    }

    /// "Switch the look to the notch", with a scripted model that changes the setting and
    /// finishes in the same reply: the task ends after one step, with no look at the screen and
    /// no action on the Mac. Then "Are spoken replies on?", read and answered in the same reply:
    /// the closing words were written before the value was seen, so the model is asked again.
    private static func checkTask(values: () -> [OwnSetting: String], own: OwnSettings, told: () -> [String]) async {
        func check(_ name: String, _ ok: Bool) { WingsuitTests.check(name, ok) }
        guard let screen = NSScreen.screens.first else { check("test display present", false); return }
        let log = Project.scratch("settings-task").appending(path: "history.md")
        let history = History(file: log)
        defer { _ = history.clear() }

        /// Runs one request against a model that gives `replies` in turn (the last one again if
        /// asked for more): how many replies it gave, how many looks, the words said at the end,
        /// whether it ended without a problem, and what each step's client said about built-in
        /// search.
        func scripted(_ request: String, practice: Bool = true, replies: [[ToolCall]],
                      failure: ModelError? = nil) async -> (rounds: Int, looks: Int, said: String?, clean: Bool, search: [Bool?]) {
            // Only the in-memory settings and finish tools can run, even when testing the On path.
            precondition(replies.allSatisfy { $0.allSatisfy { ["wingsuit_settings", "done"].contains($0.name) } })
            let canvas = Canvas { complete in complete(nil) }
            canvas.dryRun = true
            let executor = Executor()
            executor.dryRun = practice
            let runner = TaskRunner(executor: executor, canvas: canvas, history: history)
            runner.ownSettings = own
            var looks = 0
            runner.observe = { _, _ in
                looks += 1
                return try ControlSelfTest.grey(0.5)
            }
            runner.marks = { _ in [] }
            runner.settle = { _ in }
            var rounds = 0
            var search: [Bool?] = []
            runner.nextStep = { client, _, _, _, _ in
                if let failure { return AsyncThrowingStream { $0.finish(throwing: failure) } }
                let calls = replies[min(rounds, replies.count - 1)]
                rounds += 1
                search.append(client.webSearch)
                return AsyncThrowingStream { continuation in
                    for call in calls {
                        continuation.yield(.callOpened(name: call.name))
                        continuation.yield(.callClosed(call))
                    }
                    continuation.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: nil)))
                    continuation.finish()
                }
            }
            var said: String?
            runner.onMessage = { text, streaming, _ in if !streaming, !text.isEmpty { said = text } }
            let ended = AsyncStream<String?>.makeStream()
            runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
            let choice = ModelChoice(provider: .anthropic, baseURL: "http://127.0.0.1", model: "claude-opus-5-5", source: "fixture")
            runner.run(request, choice: choice, key: "test", screen: screen)
            var problem: String?? = .none
            for await end in ended.stream { problem = end }
            return (rounds, looks, said, problem == .some(nil), search)
        }
        func call(_ id: String, _ name: String, _ json: String) -> ToolCall { ToolCall(id: id, name: name, arguments: Data(json.utf8)) }

        let before = values()
        let messages = told()
        let preview = await scripted("Switch the look to the notch", replies: [
            [call("s1", "wingsuit_settings", #"{"setting":"composer_style","value":"notch"}"#), call("d1", "done", "{}")],
            [call("d2", "done", #"{"message":"Practice kept your settings unchanged."}"#)]
        ])
        let previewLog = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        check("Practice returns the refusal to the model without saving or announcing a change",
              preview.clean && preview.rounds == 2 && values() == before && told() == messages
                && !previewLog.contains("setting changed by the model"))

        let change = await scripted("Switch the look to the notch", practice: false, replies: [
            [call("s1", "wingsuit_settings", #"{"setting":"composer_style","value":"notch"}"#), call("d1", "done", "{}")],
        ])
        check("changing Wingsuit's own setting finishes in one step, with one look (\(change.rounds) replies, \(change.looks) looks)",
              change.clean && change.rounds == 1 && change.looks == 1 && values()[.composerStyle] == "notch")
        check("the owner was told the change in one line", told().last == "Composer: Notch.")
        let written = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        check("the task's History records the change and no action on the Mac",
              written.contains("setting changed by the model: composer winged mic -> notch") && !written.contains("action:"))

        let spoken = values()[.spokenReplies] ?? "?"
        let read = await scripted("Are spoken replies on?", replies: [
            [call("s1", "wingsuit_settings", #"{"setting":"spoken_replies"}"#), call("d1", "done", #"{"message":"A guess."}"#)],
            [call("d2", "done", "{\"message\":\"Spoken replies are \(spoken).\"}")],
        ])
        check("a setting read with done in the same reply goes back to the model, whose answer is the one said (\(read.rounds) replies, said \(read.said ?? "nothing"))",
              read.clean && read.rounds == 2 && read.said == "Spoken replies are \(spoken).")
        check("every step of a task carries the search decision made when it began (\(read.search))",
              read.search.count == 2 && read.search.allSatisfy { $0 != nil } && Set(read.search).count == 1
                && change.search.allSatisfy { $0 != nil })

        let failed = await scripted("Check provider failure", replies: [],
                                    failure: .provider(status: 500, message: "private-provider-detail"))
        let errorLog = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        check("provider errors leave only a local description in History",
              !failed.clean && errorLog.contains("problem:") && !errorLog.contains("private-provider-detail"))
    }
}
