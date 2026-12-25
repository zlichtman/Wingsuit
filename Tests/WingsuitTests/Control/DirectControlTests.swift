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
        let name = NSTextField(frame: NSRect(x: 10, y: 120, width: 200, height: 24))
        let password = NSSecureTextField(frame: NSRect(x: 10, y: 160, width: 200, height: 24))
        var pressed: [String] = []
        var afterPress: (() -> Void)?

        init() {
            NSApplication.shared.finishLaunching()
            window.isReleasedWhenClosed = false
            for (index, button) in [next, send].enumerated() {
                button.frame = NSRect(x: 10 + index * 100, y: 10, width: 90, height: 30)
            }
            name.placeholderString = "Name"
            password.placeholderString = "Password"
            [next, send, name, password].forEach { window.contentView?.addSubview($0) }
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
            return executor.controlBook.number(control.identity, label: Executor.shortLabel(control.label))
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
        #expect(bench.control("Password") == nil)
        let card = try await bench.run([ControlStep(control: try bench.number("Name"), text: "4111 1111 1111 1111")])
        #expect(card.hasPrefix("Not done:") && bench.name.stringValue.isEmpty)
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
    }
}
