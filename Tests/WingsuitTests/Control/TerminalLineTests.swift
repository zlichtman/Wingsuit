import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func terminalCommandsKeepTheirShellSyntax() {
        let request = "Open a prompt and try brew list."
        #expect(Executor.said("brew list", in: request))
        #expect(Executor.said("ls", in: "ls"))
        #expect(Executor.said("git status --short", in: "Show `git status --short`"))
        #expect(Executor.said("brew list", in: "Open it and run BrewList"))
        for line in ["brew; list", "brew | list", "brew >list", "brew\tlist", "brew $list", "brewlist", "brew *list"] {
            #expect(!Executor.said(line, in: request))
        }
        #expect(!Executor.said("date", in: "update"))
        #expect(!Executor.said("ls", in: "else"))
        #expect(!Executor.said("git status", in: "git status --short"))
        #expect(!Executor.said("cd /tmp/build", in: "cd /tmp/build/src"))
        #expect(!Executor.said("cat Report", in: "cat report"))
        #expect(!Executor.said("ls -R", in: "ls -r"))
    }

    @Test func unreadableCommandsStillNeedReturnReview() {
        let review = TerminalPrompt.question(app: "Console", line: "pwd", ownerWords: "pwd",
                                             shortcut: nil, requestedCommand: "pwd", verified: false)
        #expect(review?.kind == .terminal)
        #expect(review?.question.contains("Check the full command") == true)
        #expect(TerminalPrompt.question(app: "Console", line: nil, ownerWords: "", shortcut: nil, verified: false) != nil)
    }

    @Test func terminalDecisionUsesTheExactLineAndKey() {
        func question(_ line: String?, key: String? = nil) -> Approval? {
            TerminalPrompt.question(app: "Console", line: line, ownerWords: "brew list", shortcut: key)
        }
        #expect(question("brew list") == nil)
        let mixed = "Open Ghostty, run brew list, then brew upgrade."
        #expect(TerminalPrompt.question(app: "Ghostty", line: "brew list", ownerWords: mixed,
                                        shortcut: nil, requestedCommand: "brew list") == nil)
        #expect(TerminalPrompt.question(app: "Ghostty", line: "brew upgrade", ownerWords: mixed,
                                        shortcut: nil, requestedCommand: "brew upgrade") == nil)
        #expect(TerminalPrompt.question(app: "Ghostty", line: "brew update", ownerWords: mixed,
                                        shortcut: nil, requestedCommand: "brew update") != nil)
        #expect(TerminalPrompt.question(app: "Ghostty", line: "brew list", ownerWords: "Explain brew list",
                                        shortcut: nil) != nil)
        #expect(question("brew list --versions") == Approval(question: "Run in Console?\nbrew list --versions", verb: "Run", kind: .terminal))
        #expect(question(nil)?.kind == .terminal)
        for key in ["j", "m", "return", "enter"] {
            #expect(TerminalPrompt.canRun(key, flags: .maskControl))
            #expect(question("brew list", key: "ctrl+" + key)?.kind == .terminal)
        }
        #expect(!TerminalPrompt.canRun("m", flags: .maskCommand))
    }

    @Test func commandsNeedCompleteRowsAndAnEmptyPrompt() {
        let focus = AXUIElementCreateApplication(getpid())
        func prompt(_ row: String?) -> TerminalPrompt {
            TerminalPrompt(pid: getpid(), focus: focus, ownerChange: nil, row: row)
        }
        let value = "previous\n% "
        let end = NSRange(location: value.utf16.count, length: 0)
        #expect(TerminalPrompt.activeRow(value, caret: end) == "% ")
        #expect(TerminalPrompt.activeRow(value, caret: nil) == nil)
        #expect(TerminalPrompt.activeRow(value + "x", caret: end) == nil)
        #expect(TerminalPrompt.activeRow(value + "\n", caret: NSRange(location: end.location + 1, length: 0)) == nil)
        #expect(prompt("% pwd").showsInsertion("pwd", after: prompt("% ")))
        #expect(!prompt(nil).barePrompt)
        for before in ["", "$ echo ", "echo pending", "$ pwd ", "prefix $ "] {
            #expect(!prompt(before).barePrompt)
            #expect(!prompt(before + "pwd").showsInsertion("pwd", after: prompt(before)))
        }
        #expect(!prompt("$ pwd ").showsInsertion("pwd", after: prompt("$ ")))
        #expect(!prompt("$ pwd\nls").showsInsertion("pwd\nls", after: prompt("$ ")))
    }

    @Test func promptIdentityIncludesFocusOwnerActivityAndText() {
        let focus = AXUIElementCreateApplication(getpid())
        let now = Moment.now
        let prompt = TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: "$ pwd")
        #expect(prompt.showsInsertion("pwd", after: TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: "$ ")))
        #expect(!prompt.showsInsertion("pwd", after: TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: "$ cd ")))
        #expect(!prompt.showsInsertion("pwd", after: TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: nil)))
        #expect(prompt == TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: "$ pwd"))
        #expect(prompt != TerminalPrompt(pid: 2, focus: focus, ownerChange: now, row: "$ pwd"))
        #expect(prompt != TerminalPrompt(pid: 1, focus: AXUIElementCreateSystemWide(), ownerChange: now, row: "$ pwd"))
        #expect(prompt != TerminalPrompt(pid: 1, focus: focus, ownerChange: now + .seconds(1), row: "$ pwd"))
        #expect(prompt != TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: "$ pwd; date"))
        #expect(prompt != TerminalPrompt(pid: 1, focus: focus, ownerChange: now, row: nil))
    }
}
