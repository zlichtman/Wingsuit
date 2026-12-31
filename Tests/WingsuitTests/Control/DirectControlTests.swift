import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

/// Controls read, matched and filled through Accessibility in a window of the test process, parked
/// off every screen: a process may do that to its own without the owner's permission. Only the
/// press itself is recorded instead of made.
extension AllChecks.ControlChecks {
    @MainActor private final class Bench {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let executor = Executor()
        let next = NSButton(title: "Next", target: nil, action: nil)
        let send = NSButton(title: "Send", target: nil, action: nil)
        let wrap = NSButton(checkboxWithTitle: "Wrap lines", target: nil, action: nil)
        let name = NSTextField(frame: NSRect(x: 10, y: 120, width: 200, height: 24))
        let search = NSSearchField(frame: NSRect(x: 10, y: 200, width: 200, height: 24))
        let password = NSSecureTextField(frame: NSRect(x: 10, y: 160, width: 200, height: 24))
        var pressed: [String] = []
        var afterPress: (() -> Void)?

        init() {
            NSApplication.shared.finishLaunching()
            window.isReleasedWhenClosed = false
            for (index, button) in [next, send, wrap].enumerated() {
                button.frame = NSRect(x: 10 + index * 100, y: 10, width: 90, height: 30)
            }
            name.placeholderString = "Name"
            password.placeholderString = "Password"
            search.placeholderString = "Find records"
            [next, send, wrap, name, password, search].forEach { window.contentView?.addSubview($0) }
            window.setFrameOrigin(NSPoint(x: -9000, y: -9000))
            window.orderBack(nil)
            executor.pressControl = { [unowned self] element, _ in
                pressed.append(Executor.describeHit(element).label)
                afterPress?()
                return .done
            }
        }

        func control(_ label: String) -> Executor.Control? {
            Executor.mainWindow(of: getpid()).flatMap { Executor.read($0).controls.first { $0.label == label } }
        }

        func number(_ label: String) throws -> Int {
            let control = try #require(control(label))
            return executor.controlBook.number(control.identity, label: control.label, state: control.state)
        }

        func run(_ steps: [ControlStep]) async throws -> String {
            await executor.work(steps, in: .current, behind: true, seen: try ControlSelfTest.grey(), rules: { _ in nil })
        }
    }

    @Test func severalStepsRunInOneCallAndAreReadBack() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let steps = [ControlStep(control: try bench.number("Name"), text: "Ada"), ControlStep(control: try bench.number("Next"))]
        let result = try await bench.run(steps)
        #expect(bench.pressed == ["Next"] && bench.name.stringValue == "Ada", "\(result)")
        #expect(result.hasPrefix("Done:"))
    }

    @Test func aChangedControlOrAPasswordIsLeftAlone() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let next = try bench.number("Next")
        bench.next.title = "Delete"
        let result = try await bench.run([ControlStep(control: next)])
        #expect(result.hasPrefix("Not done:") && bench.pressed.isEmpty)
        bench.next.title = "Next"
        let retry = try await bench.run([ControlStep(control: next)])
        #expect(retry.hasPrefix("Not done:") && bench.pressed.isEmpty)
        #expect(bench.control("Password") == nil)
        let card = try await bench.run([ControlStep(control: try bench.number("Name"), text: "4111 1111 1111 1111")])
        #expect(card.hasPrefix("Not done:") && bench.name.stringValue.isEmpty)
    }

    @Test func aChangedControlBeyondTheDisplayedLabelIsLeftAlone() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let prefix = String(repeating: "a", count: 40)
        bench.next.title = prefix + " original"
        let listing = try await bench.run([])
        let line = try #require(listing.split(separator: "\n").first { $0.contains(prefix) && $0.hasPrefix("#") })
        let number = try #require(Int(line.dropFirst().prefix(while: \.isNumber)))
        #expect(!line.contains("original"))
        #expect(try bench.number(bench.next.title) == number)
        bench.next.title = prefix + " replacement"
        let result = try await bench.run([ControlStep(control: number)])
        #expect(result.hasPrefix("Not done:") && bench.pressed.isEmpty)
    }

    @Test func aRetiredControlNumberCannotBecomeValidAgain() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let original = try bench.number("Next")
        bench.next.title = "Previous"
        _ = try bench.number("Previous")
        bench.next.title = "Next"
        let current = try bench.number("Next")
        #expect(original != current)
        let result = try await bench.run([ControlStep(control: original)])
        #expect(result.hasPrefix("Not done:") && bench.pressed.isEmpty)
        _ = try await bench.run([ControlStep(control: current)])
        #expect(bench.pressed == ["Next"])
    }

    @Test func searchSubmissionMustBeConfirmedBeforeContinuing() async throws {
        for response in [Executor.Press.unanswered, .unsupported, .done] {
            let bench = Bench(); defer { bench.window.close() }
            let steps = [
                ControlStep(control: try bench.number("Name"), text: "Ada"),
                ControlStep(control: try bench.number("Find records"), text: "sample", submit: true),
                ControlStep(control: try bench.number("Next"))
            ]
            var actions: [String] = []
            bench.executor.pressControl = { _, action in
                actions.append(action)
                return action == kAXConfirmAction as String ? response : .done
            }
            let result = try await bench.run(steps)
            #expect(bench.search.stringValue == "sample")
            #expect(result.contains(Executor.filled))
            if response == .done {
                #expect(actions == [kAXConfirmAction as String, kAXPressAction as String], "\(result)")
            } else {
                #expect(actions == [kAXConfirmAction as String], "\(result)")
                let state = StepReport.state(of: result, interrupted: false)
                #expect(state == (response == .unanswered ? .unverified : .interrupted))
                if response == .unanswered { #expect(!result.contains("press return")) }
            }
        }
    }

    @Test func aStepWithAConsequenceAsksFirstAndANoStopsTheRest() async throws {
        let bench = Bench(); defer { bench.window.close() }
        var asked = 0
        bench.executor.approve = { _ in asked += 1; return .declined }
        let steps = [ControlStep(control: try bench.number("Send")), ControlStep(control: try bench.number("Next"))]
        let refused = try await bench.run(steps)
        #expect(asked == 1 && bench.pressed.isEmpty && refused.contains("declined"))
        bench.executor.approve = { _ in .approved }
        _ = try await bench.run([steps[0]])
        #expect(bench.pressed == ["Send"])
    }

    @Test func aControlDisabledDuringApprovalIsNotPressed() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let send = try bench.number("Send")
        bench.executor.approve = { _ in
            bench.send.isEnabled = false
            return .approved
        }
        let result = try await bench.run([ControlStep(control: send)])
        #expect(!bench.send.isEnabled && result.hasPrefix("Not done:") && bench.pressed.isEmpty)
    }

    @Test func aChangedCheckboxCannotBeToggledFromItsOldListing() async throws {
        let bench = Bench(); defer { bench.window.close() }
        func listed(_ state: String) async throws -> Int {
            let listing = try await bench.run([])
            let line = try #require(listing.split(separator: "\n").first { $0.contains("Wrap lines") && $0.hasPrefix("#") })
            #expect(line.contains("(\(state))"))
            return try #require(Int(line.dropFirst().prefix(while: \.isNumber)))
        }
        let original = try await listed("off")
        bench.wrap.state = .on
        let result = try await bench.run([ControlStep(control: original)])
        #expect(result.hasPrefix("Not done:") && bench.pressed.isEmpty, "\(result)")
        let updated = try await listed("on")
        #expect(original != updated)
        _ = try await bench.run([ControlStep(control: updated)])
        #expect(bench.pressed == ["Wrap lines"])
    }

    @Test func checkboxStateSurvivesReplayWithoutRecordingPrivateLabels() throws {
        var readText = false
        func value() -> Int { readText = true; return 1 }
        #expect(Executor.ToggleState(role: "AXTextField", value: value()) == nil)
        #expect(!readText)
        #expect(Executor.ToggleState(role: "AXRadioButton", value: 0) == .off)
        #expect(Executor.ToggleState(role: "AXCheckBox", value: 2) == .mixed)
        #expect(Executor.ToggleState(role: "AXCheckBox", value: nil) == .unknown)
        #expect(Executor.ToggleState(role: "AXRadioButton", value: 42) == .unknown)
        let mark = Executor.Mark(role: "checkbox", label: "Wrap", center: .zero,
                                 controlLabel: "Wrap private suffix", toggleState: .mixed)
        let data = try JSONEncoder().encode(RecordedTask.Control(mark))
        #expect(!String(decoding: data, as: UTF8.self).contains("private suffix"))
        let replay = try JSONDecoder().decode(RecordedTask.Control.self, from: data).mark
        #expect(Executor.describe([replay]).contains("“Wrap” (mixed)"))
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "toggleState")
        let oldData = try JSONSerialization.data(withJSONObject: old)
        #expect(try JSONDecoder().decode(RecordedTask.Control.self, from: oldData).mark.toggleState == nil)
    }

    @Test func anApprovalCannotFollowAWindowChange() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let other = NSWindow(contentRect: NSRect(x: -8500, y: -9000, width: 80, height: 60),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        let send = try bench.number("Send")
        bench.executor.approve = { _ in other.orderBack(nil); return .approved }
        let result = try await bench.run([ControlStep(control: send)])
        #expect(other.isVisible && result.hasPrefix("Not done:") && bench.pressed.isEmpty, "\(result)")
    }

    @Test func aNewWindowEndsTheSteps() async throws {
        let bench = Bench(); defer { bench.window.close() }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        bench.afterPress = { other.setFrameOrigin(NSPoint(x: -8000, y: -9000)); other.orderBack(nil) }
        let next = try bench.number("Next")
        let result = try await bench.run([ControlStep(control: next), ControlStep(control: next)])
        #expect(result.hasPrefix("Interrupted:") && bench.pressed == ["Next"])
    }

    @Test func onlyWellFormedStepsAreAccepted() {
        func arguments(_ json: String) -> ActionArguments? {
            TaskProgress.arguments(for: ToolCall(id: "a", name: "use_app", arguments: Data(json.utf8)))
        }
        #expect(arguments(#"{"app":"Music"}"#) != nil)
        #expect(arguments(#"{"steps":[{"control":3},{"control":4,"text":"hi","submit":true},{"menu":"File > New"}]}"#)?.steps?.count == 3)
        #expect(arguments(#"{"steps":[{}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"control":3,"menu":"File > New"}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"control":0}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"control":-9223372036854775808}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"control":1,"effect":"invalid"}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"control":1,"txt":"sample"}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"control":1,"text":null}]}"#) == nil)
        #expect(arguments(#"{"steps":[{"menu":"  "}]}"#) == nil)
        for path in ["File", "File >> Save", "File >  > Save", ">File > Save", "File > Save>"] {
            let malformed = #"{"steps":[{"control":1},{"menu":"\#(path)"}]}"#
            #expect(arguments(malformed) == nil)
        }
    }
}
