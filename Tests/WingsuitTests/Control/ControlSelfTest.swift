import AppKit
import SwiftUI
import WingsuitKernel
@testable import Wingsuit

/// Runs one task against a model server (the stand-in, Scripts/mock-model-server.py) with nothing
/// performed: the executor and the canvas only describe what they would do, and the screen is a
/// plain grey picture: a lighter grey after the first action, then unchanged, so a model on this
/// Mac gets one step with only the list of controls. Also the checks that need no server.
@MainActor
enum ControlSelfTest {
    /// The History, canvas and executor a task runs with here: nothing is performed, and every
    /// approval is granted (and printed).
    static func fixture(historyFile: URL) -> (history: History, canvas: Canvas, executor: Executor) {
        let history = History(file: historyFile)
        let canvas = Canvas()
        canvas.dryRun = true
        canvas.history = history
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        executor.history = history
        executor.approve = { approval in print("asked: \(approval.question) [\(approval.verb)]"); return .approved }
        return (history, canvas, executor)
    }

    /// The task, "Open Safari and say hi", against the server at `baseURL`, and what it wrote.
    static func runTask(provider: ProviderKind, baseURL: String, historyFile: URL) async {
        let (history, canvas, executor) = fixture(historyFile: historyFile)
        let runner = TaskRunner(executor: executor, canvas: canvas, history: history)
        runner.ask = { question in print("the model asked: \(question)"); return "The newest one." }
        var looks = 0
        runner.observe = { _, _ in
            looks += 1
            return try grey(looks == 1 ? 0.5 : 0.6)
        }
        runner.settle = { _ in }
        runner.marks = { _ in [Executor.Mark(role: "button", label: "Go", center: CGPoint(x: 100, y: 200))] }
        var added = false
        runner.onStatus = { status in
            guard let status else { return }
            print("status: \(status)")
            // Words the owner adds while the first action runs join the task.
            if !added, status.hasPrefix("Opening") {
                added = true
                print("added: \(runner.add(ownerWords: "and make the text big"))")
            }
        }
        var answers = [String]()
        var streamed = [String]()
        runner.onMessage = { text, streaming, _ in
            if streaming { streamed.append(text) } else { answers.append(text); print("message: \(text)") }
        }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        // Exercise the cloud request builder with its real endpoint policy. Only this fixture's
        // transport sends the resulting request, with a dummy key, to the loopback stand-in.
        if provider == .anthropic {
            guard ProviderKind.local.accepts(baseURL: baseURL), let target = URL(string: baseURL + "/messages") else {
                check("the stand-in is on loopback", false)
                return
            }
            runner.nextStep = { client, system, turns, tokens, _ in
                var fixture = client
                fixture.choice.baseURL = provider.baseURL
                fixture.openStream = { request in
                    var local = request
                    local.url = target
                    return try await ModelClient.open(local)
                }
                return fixture.step(system: system, turns: turns, maxTokens: tokens)
            }
        }
        let choice = ModelChoice(provider: provider, baseURL: baseURL, model: provider == .anthropic ? "claude-opus-5-5" : "test-model", source: "self-test")
        runner.run("Open Safari and say hi", choice: choice, key: provider == .anthropic ? "test-key" : nil, screen: NSScreen.screens[0])
        for await end in ended.stream { print("ended: \(end ?? "finished")") }
        check("one complete answer, with no temporary tool preface",
              answers.count == 1 && answers.first?.isEmpty == false &&
              streamed.allSatisfy { answers.first?.hasPrefix($0) == true && !$0.isEmpty })
        let written = (try? String(contentsOf: historyFile, encoding: .utf8)) ?? ""
        check("the added words joined the same task", written.components(separatedBy: "\n## ").count == 2 && written.contains("added while working"))
        check("History has step timings", written.contains("timings: first byte"))
        check("History says how long each step spent looking, on the model and acting", written.contains("step: looking") && written.contains(", acting "))
    }

    /// Stop ends a wait for an app at once, instead of after its three seconds, so nothing that
    /// was to follow the wait (Spotlight's keys, a launch) runs after the owner stopped the task.
    static func checkStop() async {
        let began = Date()
        let wait = Task { @MainActor in
            await Executor.waitFor(until: Date().addingTimeInterval(3),
                                   notifications: [Notification.Name("WingsuitSelfTestNeverPosted")]) { false }
        }
        try? await Task.sleep(for: .milliseconds(50))
        wait.cancel()
        _ = await wait.value
        let took = Date().timeIntervalSince(began)
        check("Stop ends a wait for an app at once", took < 0.5, detail: "\(String(format: "%.2f", took)) s")
    }

    static func checkSettings() {
        func check(_ name: String, _ ok: Bool) { WingsuitTests.check("Settings \(name)", ok) }
        let settings = SettingsModel()
        let attach = settings.attach
        attach.key = "test"
        attach.cancel()
        check("dismissal clears key", attach.key.isEmpty && attach.step == .choose)
        attach.choose(LocalServer(name: "Fixture", baseURL: "http://127.0.0.1", models: ["sample"]))
        attach.canApply = { false }
        attach.finish()
        check("active task prevents model changes", attach.problem != nil)
        let suite = "Wingsuit.SettingsFixture.\(UUID().uuidString)"
        guard let defaults = FixtureDefaults.suite(suite) else { check("fixture defaults", false); return }
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let voiceOptions = SettingsModel(defaults: defaults)
        check("auto listening is opt-in", !voiceOptions.listenOnOpen &&
              !ComposerOpening.user.shouldListen(enabled: false, active: true, wasVisible: false))
        voiceOptions.listenOnOpen = true
        check("auto listening persists on explicit opens", SettingsModel(defaults: defaults).listenOnOpen &&
              ComposerOpening.user.shouldListen(enabled: true, active: false, wasVisible: false) &&
              ComposerOpening.launch.shouldListen(enabled: true, active: true, wasVisible: false))
        check("passive openings stay silent", !ComposerOpening.automatic.shouldListen(enabled: true, active: true, wasVisible: false) &&
              !ComposerOpening.launch.shouldListen(enabled: true, active: false, wasVisible: false) &&
              !ComposerOpening.user.shouldListen(enabled: true, active: true, wasVisible: true))
        let speaker = SpokenReplies(defaults: defaults)
        check("speech starts off", !speaker.enabled)
        speaker.enabled = true
        speaker.listening = true
        speaker.speak("This must stay silent.")
        check("listening blocks speech", !speaker.speaking && SpokenReplies(defaults: defaults).enabled)
        // Clearing a history also clears its sibling task and timing files.
        let file = Project.scratch("control-chat").appending(path: "History.md")
        let history = History(file: file)
        history.begin("Test message", model: "fixture")
        history.record(.reply, "First line\nSecond line")
        check("conversation and reply grouped", history.sections().first?.lines.count == 2)
        history.begin("Hey Wingsuit, can you please play my Morning Mix in Spotify.", model: "fixture")
        history.record(.request, "added while working: Skip the first song")
        history.record(.action, "Playback started")
        history.record(.reply, "Playing now.")
        settings.open(.history)
        settings.sections = history.sections()
        settings.selectedChatID = settings.sections.first?.id
        if let chat = settings.selectedChat {
            check("clean label from first request", chat.chatTitle == "Play my Morning Mix in Spotify")
            check("follow-up belongs to one chat", settings.sections.count == 2 &&
                  chat.entries[1].text == "Skip the first song" && !chat.matches("Test message"))
            check("search includes activity and replies", chat.matches("playback started") && chat.matches("playing now"))
            let saved = try? Data(contentsOf: file)
            check("rename chat locally", history.rename(chat, to: "Morning\nradio"))
            settings.sections = History(file: file).sections()
            let renamed = settings.selectedChat
            check("rename persists without changing transcript", renamed?.customTitle == "Morning radio" &&
                  renamed?.lines == chat.lines && renamed?.matches("morning radio") == true)
            check("stale rename rejected", !history.rename(chat, to: "Stale"))
            if let renamed {
                check("automatic name restored exactly", history.rename(renamed, to: "") &&
                      (try? Data(contentsOf: file)) == saved)
            }
            history.begin("Another task", model: "fixture")
            settings.sections = history.sections()
            check("refresh keeps opened chat", settings.selectedChat == chat)
            settings.open(.history)
            check("back to chat list", settings.selectedChat == nil)
            settings.selectedChatID = chat.id
        } else { check("chat opens", false) }
        check("clear removes test history", history.clear() && history.sections().isEmpty)
        settings.sections = history.sections()
        check("clearing resets selection", settings.selectedChatID == nil)
    }

    /// The safety rules the stand-in server cannot see, checked here with nothing performed. Each
    /// prints "check: … ok" or "check: … FAILED" to the run's log.
    static func checkSafetyRules(executor: Executor, canvas: Canvas, history: History) async {
        func check(_ name: String, _ passed: Bool) { WingsuitTests.check(name, passed) }

        // An event carrying the old fixed tag, or any tag, from elsewhere is the owner's.
        if let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
            event.setIntegerValueField(.eventSourceUserData, value: 0x5749_4E47)
            check("the old fixed tag is not Wingsuit's", !Executor.isOwn(event))
            event.setIntegerValueField(.eventSourceUserData, value: Executor.tag)
            event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()) + 1)
            check("this launch's tag from another process is not Wingsuit's", !Executor.isOwn(event))
        }

        check("a Luhn-valid card number is refused", Secrets.kind(in: "4111 1111 1111 1111") != nil)
        // A card number with more digits after it (a CVV, an expiry), or written with other spacing.
        for text in ["4111111111111111 123", "Card 4111 1111 1111 1111 12", "4111  1111 1111 1111", "4111.1111.1111.1111"] {
            check("a card number in \u{201C}\(text)\u{201D} is refused", Secrets.kind(in: text) == "a card number")
        }
        check("a Social Security number is refused", Secrets.kind(in: "123-45-6789") != nil)
        check("a Social Security number with spaces is refused", Secrets.kind(in: "123 45 6789") != nil)
        check("a Password field is refused", Secrets.field("Password") != nil)
        check("ordinary text is typed", Secrets.kind(in: "Meet at 10:30 on 2026-12-17") == nil)
        check("a ZIP+4 code is typed", Secrets.kind(in: "zip 94105-1234") == nil)

        // Every line break and Enter is a Return (asked about where it may send); other control
        // characters are refused.
        check("a carriage return is a Return", Executor.typedLines("query\r") == ["query", ""])
        check("CRLF is one Return", Executor.typedLines("a\r\nb") == ["a", "b"])
        check("Enter (U+0003) and a line separator are Returns", Executor.typedLines("a\u{3}b\u{2028}c") == ["a", "b", "c"])
        check("a tab is typed", Executor.typedLines("a\tb") == ["a\tb"])
        check("another control character is refused", Executor.typedLines("a\u{1B}b") == nil)

        check("Safari is an exact app name", Executor.findApp("Safari")?.exact == true)
        check("a partial app name is not exact", Executor.findApp("Safar")?.exact == false)
        check("System Settings is the owner's alone; a terminal is worked like any app, and Return there is asked about",
              Executor.isOwnersAlone("com.apple.systempreferences") && !Executor.terminals.contains { Executor.isOwnersAlone($0) }
                && Executor.returnQuestion(bundleID: "com.apple.Terminal", appName: "Terminal", context: Executor.FocusContext())?.kind == .terminal)
        check("deletion asks, ordinary keys leave the owner uninterrupted",
              !Executor.needsShortcutApproval("d", flags: .maskCommand)
                && Executor.needsShortcutApproval("delete", flags: [])
                && !Executor.needsShortcutApproval("space", flags: [])
                && !Executor.needsShortcutApproval("return", flags: [])
                && !Executor.needsShortcutApproval("a", flags: [])
                && !Executor.needsShortcutApproval("tab", flags: .maskShift)
                && !Executor.needsShortcutApproval("down", flags: []))
        check("a near-miss app name is a near match", Executor.distance("ghosty", "ghostty") == 1 && Executor.distance("safri", "safari") == 1)
        check("Safari is not the owner's alone", !Executor.isOwnersAlone("com.apple.Safari"))

        // Typed text is written down as its length and source, never its value.
        let words = "Dear Jane, thanks"
        let call = ToolCall(id: "check", name: "type_text", arguments: Data("{\"text\":\"\(words)\"}".utf8))
        if let seen = try? grey() {
            _ = await executor.perform(call, seen: seen)
            let written = (try? String(contentsOf: history.file, encoding: .utf8)) ?? ""
            check("History shows typed text as a count", written.contains("requested \(words.count) characters") && !written.contains(words))
        } else {
            check("History shows typed text as a count (no picture to run it with)", false)
        }
        await CanvasChecks.run(check)
    }

    /// How requests and streamed replies are put together, checked without a server.
    static func checkWire() {
        func check(_ name: String, _ passed: Bool) { WingsuitTests.check(name, passed) }

        // Five pictures: Claude's transcript is append-only, every picture and thinking block kept.
        let thinking = (try? JSONSerialization.data(withJSONObject: [["type": "thinking", "thinking": "", "signature": "s"],
                                                                     ["type": "tool_use", "id": "a", "name": "wait", "input": [String: Any]()]])) ?? Data()
        let call = ToolCall(id: "a", name: "wait", arguments: Data("{}".utf8))
        var turns: [AgentTurn] = [.request(text: "go", image: Data("p".utf8))]
        for _ in 0..<4 {
            turns.append(.reply(text: "", calls: [call], anthropicContent: thinking))
            turns.append(.results([ToolResult(id: "a", name: "wait", text: "Waited.")], image: Data("p".utf8)))
        }
        turns.append(.reply(text: "", calls: [call], anthropicContent: thinking))
        turns.append(.results([ToolResult(id: "a", name: "wait", text: "Waited.")], image: nil, ownerWords: ["and the blue one"]))
        let haiku = (try? ModelClient.anthropicMessages(turns, model: "claude-haiku-5-5")) ?? []
        let blocks = haiku.flatMap { $0["content"] as? [[String: Any]] ?? [] }
        check("Claude gets every picture", blocks.filter { $0["type"] as? String == "image" }.count == 5)
        check("every reply's thinking goes back", blocks.filter { $0["type"] as? String == "thinking" }.count == 5)
        func wire(_ messages: [[String: Any]]) -> [Data] {
            messages.map { (try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])) ?? Data() }
        }
        let shorter = (try? ModelClient.anthropicMessages(Array(turns.dropLast(2)), model: "claude-haiku-5-5")) ?? []
        check("a longer transcript starts with the shorter one, unchanged",
              !shorter.isEmpty && Array(wire(haiku).prefix(shorter.count)) == wire(shorter))
        let last = haiku.last?["content"] as? [[String: Any]] ?? []
        check("Haiku gets the owner's added words after the last tool result",
              haiku.last?["role"] as? String == "user" && last.count == 2 && last[0]["type"] as? String == "tool_result"
                && (last[1]["text"] as? String)?.contains("the blue one") == true)
        let opus = (try? ModelClient.anthropicMessages(turns, model: "claude-opus-5-5")) ?? []
        check("Opus gets the owner's added words as a system message after the results",
              opus.last?["role"] as? String == "system" && opus[opus.count - 2]["role"] as? String == "user")

        // A streamed Claude reply, put back together exactly.
        var reader = AnthropicStreamReader()
        let events: [[String: Any]] = [
            ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "t", "name": "click", "input": [String: Any]()]],
            ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "{\"x\": 1"]],
            ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "0, \"y\": 2}"]],
            ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ]
        var closed: [ToolCall] = []
        for event in events {
            for case .callClosed(let call) in (try? reader.take(event)) ?? [] { closed.append(call) }
        }
        let reply = try? reader.reply()
        let content = reply?.anthropicContent.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        let input = closed.first.flatMap { try? JSONSerialization.jsonObject(with: $0.arguments) as? [String: Int] }
        check("a streamed Claude tool call arrives whole", closed.count == 1 && input == ["x": 10, "y": 2])
        check("a streamed thinking block is kept with its signature",
              content.first?["signature"] as? String == "sig" && content.first?["thinking"] as? String == "")

        // A streamed chat reply: a call is complete when the next begins.
        var chat = ChatStreamReader()
        var chatClosed: [String] = []
        let chunks: [[String: Any]] = [
            ["choices": [["delta": ["tool_calls": [["index": 0, "id": "c1", "function": ["name": "click", "arguments": "{\"x\":"]]]]]]],
            ["choices": [["delta": ["tool_calls": [["index": 0, "function": ["arguments": "5,\"y\":6}"]]]]]]],
            ["choices": [["delta": ["tool_calls": [["index": 1, "id": "c2", "function": ["name": "done", "arguments": "{}"]]]]]]],
            ["choices": [["delta": [String: Any](), "finish_reason": "tool_calls"]]],
        ]
        for chunk in chunks {
            for case .callClosed(let call) in (try? chat.take(chunk)) ?? [] { chatClosed.append(call.name) }
        }
        check("streamed chat calls close in order", chatClosed == ["click", "done"] && chat.reply().calls.first?.arguments == Data("{\"x\":5,\"y\":6}".utf8))
        check("a chat reply with a finish reason has ended", chat.ended)

        // Whole calls each in a chunk of their own, all at index 0 or with no index (Ollama,
        // Gemini's compatible endpoint): each keeps its own arguments.
        var whole = ChatStreamReader()
        var wholeClosed: [ToolCall] = []
        let wholeChunks: [[String: Any]] = [
            ["choices": [["delta": ["tool_calls": [["index": 0, "id": "w1", "function": ["name": "click", "arguments": "{\"x\":1,\"y\":2}"]]]]]]],
            ["choices": [["delta": ["tool_calls": [["index": 0, "id": "w2", "function": ["name": "click", "arguments": "{\"x\":3,\"y\":4}"]]]]]]],
            ["choices": [["delta": ["tool_calls": [["function": ["name": "drag", "arguments": ["x": 5, "y": 6, "to_x": 7, "to_y": 8]]]]]]]],
            ["choices": [["delta": ["tool_calls": [["function": ["name": "done", "arguments": ["message": "ok"]]]]]]]],
            ["choices": [["delta": [String: Any](), "finish_reason": "tool_calls"]]],
        ]
        for chunk in wholeChunks {
            for case .callClosed(let call) in (try? whole.take(chunk)) ?? [] { wholeClosed.append(call) }
        }
        func number(_ call: ToolCall?, _ key: String) -> Int? {
            (call.flatMap { try? JSONSerialization.jsonObject(with: $0.arguments) as? [String: Any] })?[key] as? Int
        }
        check("whole chat calls sharing index 0 stay apart",
              wholeClosed.map(\.name) == ["click", "click", "drag", "done"] && wholeClosed.map(\.id).prefix(2) == ["w1", "w2"]
                && number(wholeClosed.first, "x") == 1 && number(wholeClosed.dropFirst().first, "x") == 3
                && number(wholeClosed.dropFirst(2).first, "to_x") == 7)

        // A chat reply cut off by its length limit: the call being written is never acted on.
        var cut = ChatStreamReader()
        var cutClosed = 0
        let cutChunks: [[String: Any]] = [
            ["choices": [["delta": ["tool_calls": [["index": 0, "id": "k1", "function": ["name": "type_text", "arguments": "{\"text\": \"Dear Ja"]]]]]]],
            ["choices": [["delta": [String: Any](), "finish_reason": "length"]]],
        ]
        for chunk in cutChunks {
            for case .callClosed in (try? cut.take(chunk)) ?? [] { cutClosed += 1 }
        }
        let cutReply = cut.reply()
        check("a chat call cut off by the length limit is not acted on",
              cutClosed == 0 && cutReply.calls.isEmpty && cutReply.truncated && cutReply.droppedCalls == 1)
        var open = ChatStreamReader()
        _ = try? open.take(["choices": [["delta": ["content": "Safari is"]]]])
        check("a chat stream with no finish reason has not ended", !open.ended)

        // A Claude reply cut off by max_tokens: its half-written call is not acted on or sent back.
        var cutClaude = AnthropicStreamReader()
        var cutClaudeClosed = 0
        let cutEvents: [[String: Any]] = [
            ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "u", "name": "open_app", "input": [String: Any]()]],
            ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "{\"name\": \"Saf"]],
            ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "max_tokens"]],
            ["type": "message_stop"],
        ]
        for event in cutEvents {
            for case .callClosed in (try? cutClaude.take(event)) ?? [] { cutClaudeClosed += 1 }
        }
        let cutClaudeReply = try? cutClaude.reply()
        let cutContent = cutClaudeReply?.anthropicContent.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        check("a Claude call cut off by max_tokens is not acted on or sent back",
              cutClaudeClosed == 0 && cutClaudeReply?.calls.isEmpty == true && cutClaudeReply?.truncated == true
                && cutContent.count == 1 && cutContent.first?["type"] as? String == "thinking")
        var unfinished = AnthropicStreamReader()
        for event in cutEvents.prefix(5) { _ = try? unfinished.take(event) }
        check("a Claude stream with no message_stop has not ended", !unfinished.stopped)
    }

    static func grey(_ shade: CGFloat = 0.5, capturedAt: Moment = .now) throws -> Sighting {
        let size = CGSize(width: 1568, height: 1023)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ScreenEyes.Problem.noPicture }
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        guard let image = context.makeImage() else { throw ScreenEyes.Problem.noPicture }
        return Sighting(displayID: CGMainDisplayID(), frame: CGRect(x: 0, y: 0, width: 1736, height: 1133), scale: 1568 / 1736,
                        image: image, jpeg: Data("jpeg".utf8), capturedAt: capturedAt)
    }
}
