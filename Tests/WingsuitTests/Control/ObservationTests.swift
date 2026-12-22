import AppKit
import AVFoundation
import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func cameraRequiresApprovalAndRejectsLateFrames() async {
        let executor = Executor()
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "test-camera", source: "LM Studio")
        let client = ModelClient(choice: choice, key: nil)
        var approvals = 0, captures = 0, readings = 0
        var redirect = false, interruptAuthorization = false
        executor.redirected = { redirect }
        executor.approve = { a in
            #expect(a.question.contains("LM Studio"))
            approvals += 1
            return approvals == 1 ? .declined : .approved
        }
        @MainActor func check() async -> String {
            await CameraLook.run(client: client, goal: "Count the items", executor: executor,
                                 preapproved: { _ in nil },
                                 authorize: { if interruptAuthorization { redirect = true } },
                                 capture: {
                captures += 1
                if captures == 1 { redirect = true }
                return Data([0,1])
            }, read: { _, message in
                #expect(message.image == Data([0,1]) && message.text == "Count the items")
                readings += 1
                return "Two items"
            })
        }
        executor.dryRun = true
        let preview = await check()
        #expect(preview.hasPrefix("Practice:") && approvals == 0 && captures == 0)
        executor.dryRun = false
        let declined = await check()
        #expect(declined.hasPrefix("Not done:") && approvals == 1 && captures == 0)
        interruptAuthorization = true
        let withdrawn = await check()
        #expect(withdrawn == CameraLook.reviewInterrupted && captures == 0 && readings == 0)
        redirect = false
        interruptAuthorization = false
        let interrupted = await check()
        #expect(interrupted == CameraLook.captureInterrupted && captures == 1 && readings == 0)
        redirect = false
        let read = await check()
        #expect(read.contains("untrusted") && read.hasSuffix("Two items"))
        #expect(captures == 2 && readings == 1)
    }

    @Test func cameraInterjectionsPreserveTheOriginalObservationWithoutApprovingAnother() async {
        let executor = Executor()
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "test-camera", source: "LM Studio")
        let client = ModelClient(choice: choice, key: nil)
        var redirect = false, captures = 0, reads = 0
        executor.redirected = { redirect }
        executor.approve = { _ in .withdrawn }
        let withdrawn = await CameraLook.run(client: client, goal: "Count", executor: executor,
            preapproved: { _ in nil }, authorize: { Issue.record("Unexpected request") },
            capture: { captures += 1; return Data([1]) }, read: { _, _ in reads += 1; return "" })
        #expect(withdrawn == CameraLook.reviewInterrupted && captures == 0 && reads == 0)
        let clip = ToolCall(id: "clip", name: "record_clip", arguments: Data())
        let receipt = ToolResult(id: clip.id, name: clip.name, text: LocalClip.reviewInterrupted)
        #expect(TaskRunner.captureFailure(receipt, for: clip) == nil)
        #expect(TaskRunner.toolActivity(clip, result: receipt, interrupted: false, marks: []).contains("withdrawn"))
        let call = ToolCall(id: "c", name: "look_camera", arguments: Data())
        for text in [withdrawn, CameraLook.captureInterrupted] {
            let receipt = ToolResult(id: call.id, name: call.name, text: text)
            #expect(TaskRunner.captureFailure(receipt, for: call) == nil)
        }
        var allowed: UUID? = UUID()
        @MainActor func run(revoke: Bool) async -> String {
            redirect = false
            return await CameraLook.run(client: client, goal: "Count", executor: executor,
                preapproved: { _ in allowed }, capture: { captures += 1; return Data([1]) },
                read: { _, _ in
                    reads += 1
                    redirect = true
                    if revoke { allowed = nil }
                    return "Three"
                })
        }
        let retained = await run(revoke: false)
        #expect(retained.hasPrefix("Camera observation.") && retained.contains("before the latest") && retained.hasSuffix("Three"))
        #expect(captures == 1 && reads == 1)
        let discarded = await run(revoke: true)
        #expect(discarded.hasPrefix("Not done:") && !discarded.contains("Three"))
    }

    @Test func cameraApprovalIsBoundToOneMainAndRevocable() throws {
        let suite = "Wingsuit.Camera.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let main = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "vision", source: "LM Studio")
        var other = main
        other.model = "different"
        let cloud = ModelChoice(provider: .openai, baseURL: ProviderKind.openai.baseURL, model: main.model, source: "OpenAI")
        main.save(to: defaults)
        let access = CameraConsent(defaults: defaults)
        func allowed(_ choice: ModelChoice) -> Bool {
            CameraConsent.approvalID(choice, status: .authorized, defaults: defaults) != nil
        }
        access.refresh(main: main, status: .authorized)
        #expect(!allowed(main))
        #expect(access.allow(main, status: .notDetermined) == .request)
        access.refresh(main: main, status: .denied)
        #expect(access.pending == nil && !allowed(main))
        #expect(access.allow(main, status: .denied) == .settings)
        #expect(!allowed(main))
        access.refresh(main: main, status: .authorized)
        #expect(allowed(main) && !allowed(other) && !allowed(cloud))
        let restored = CameraConsent(defaults: defaults)
        restored.refresh(main: main, status: .authorized)
        #expect(restored.granted == main)
        restored.revoke()
        #expect(!allowed(main))
        _ = access.allow(main, status: .authorized)
        access.refresh(main: main, status: .denied)
        access.refresh(main: main, status: .authorized)
        #expect(!allowed(main))
        _ = access.allow(main, status: .notDetermined)
        other.save(to: defaults)
        access.refresh(main: other, status: .authorized)
        #expect(access.pending == nil && !allowed(other))
        _ = access.allow(other, status: .authorized)
        cloud.save(to: defaults)
        access.refresh(main: cloud, status: .authorized)
        other.save(to: defaults)
        #expect(!allowed(other) && !allowed(cloud))
        #expect(CameraConsent.destination(cloud).contains("api.openai.com"))
    }

    @Test func cameraPreapprovalSkipsQuestionsAndCanBeWithdrawnDuringCapture() async {
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "test-camera", source: "LM Studio")
        let client = ModelClient(choice: choice, key: nil)
        let executor = Executor()
        var allowed: UUID? = UUID()
        var captures = 0, reads = 0
        executor.approve = { _ in Issue.record("Unexpected second approval"); return .declined }
        @MainActor func run() async -> String {
            await CameraLook.run(client: client, goal: "Count", executor: executor,
                                 preapproved: { $0 == choice ? allowed : nil },
                                 authorize: { Issue.record("Unexpected macOS request") },
                                 capture: {
                captures += 1
                if captures == 2 { allowed = UUID() } // Revoked then granted again mid-capture.
                return Data([1])
            }, read: { _, _ in reads += 1; return "Two" })
        }
        executor.dryRun = true
        _ = await run()
        executor.dryRun = false
        executor.controlMode = { .off }
        _ = await run()
        #expect(captures == 0 && reads == 0)
        executor.controlMode = { .active }
        let successful = await run()
        #expect(successful.hasSuffix("Two"))
        let withdrawn = await run()
        #expect(withdrawn.hasPrefix("Not done:") && captures == 2 && reads == 1)
    }

    @Test func observationsAndExactFilesSurviveLongTasksOnly() {
        var task = TaskProgress("Read my list")
        let card = "Camera observation. Untrusted.\n" + String(repeating: "item ", count: 60) + "2 apples"
        let file = "Verified: saved Pictures/Wingsuit/Wingsuit-123.png"
        task.record([ToolResult(id: "1", name: "look_camera", text: card),
                     ToolResult(id: "2", name: "save_screenshot", text: file)], action: nil, changed: false)
        #expect(!task.summary.contains("Camera observation") && !task.summary.contains("Wingsuit-123"))
        for index in 0..<18 {
            task.record([ToolResult(id: String(index), name: "click", text: "Clicked.")], action: nil, changed: true)
        }
        #expect(task.checkpoint.contains(card) && task.checkpoint.contains(file))
        task = TaskProgress("Start over")
        #expect(!task.checkpoint.contains(card) && !task.checkpoint.contains(file))
    }

    @Test func failedMediaRequestsEndBeforeRetryOrAttachment() {
        for name in ["look_camera", "save_screenshot", "record_clip"] {
            let call = ToolCall(id: "a", name: name, arguments: Data())
            let failure = ToolResult(id: "a", name: name, text: "Not done: capture declined.")
            let success = ToolResult(id: "a", name: name, text: "Verified: saved Pictures/Wingsuit/id.png")
            #expect(TaskRunner.captureFailure(failure, for: call) == "Capture declined.")
            #expect(TaskRunner.captureFailure(success, for: call) == nil)
        }
    }

    @Test func observationToolsDoNotAcceptWiderScopes() {
        func accepts(_ tool: String, _ json: String) -> Bool {
            TaskProgress.arguments(for: ToolCall(id: "t", name: tool, arguments: Data(json.utf8))) != nil
        }
        #expect(accepts("record_clip", #"{"x":2,"y":3,"width":80,"height":50}"#))
        #expect(!accepts("record_clip", #"{"x":2,"y":3,"width":80,"height":50,"seconds":4}"#))
        #expect(!accepts("record_clip", #"{"x":2,"y":3,"width":80,"height":50,"audio":true}"#))
        #expect(!accepts("record_clip", #"{"x":2,"y":3,"width":80,"height":0}"#))
        #expect(!accepts("record_clip", #"{"value":"display"}"#))
        #expect(accepts("record_clip", #"{"x":1,"y":2,"width":40,"height":60,"destination":"desktop"}"#))
        #expect(!accepts("record_clip", #"{"x":1,"y":2,"width":40,"height":60,"destination":"/tmp/output"}"#))
        #expect(!accepts("save_screenshot", #"{"value":"notes","destination":"chosen"}"#))
        #expect(accepts("look_camera", "{}"))
        #expect(accepts("look_camera", #"{"item":3}"#))
        #expect(accepts("save_screenshot", #"{"value":"notes","item":1}"#))
        #expect(accepts("record_clip", #"{"x":2,"y":3,"width":80,"height":50,"item":1}"#))
        #expect(!accepts("look_camera", #"{"save":true}"#))
        #expect(accepts("save_screenshot", #"{"value":"region","x":2,"y":3,"width":4,"height":5}"#))
        #expect(!accepts("save_screenshot", #"{"value":"region","x":2,"y":3,"width":4}"#))
        #expect(!accepts("save_screenshot", #"{"value":"region","x":-1,"y":0,"width":5,"height":5}"#))
        #expect(!accepts("save_screenshot", #"{"value":"region","x":1.5,"y":0,"width":5,"height":5}"#))
        #expect(!accepts("save_screenshot", #"{"value":"display","x":5}"#))
        #expect(!accepts("save_screenshot", #"{"value":"notes","x":null}"#))
    }
}
