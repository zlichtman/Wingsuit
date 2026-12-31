import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func longWaitIsBoundedAndCannotBroadenABadRegion() throws {
        func request(_ json: String) -> ScreenWait.Request? {
            let call = ToolCall(id: "w", name: "wait_until", arguments: Data(json.utf8))
            return TaskProgress.arguments(for: call).flatMap(ScreenWait.Request.init)
        }
        let watch = try #require(request(#"{"condition":"change","seconds":3600}"#))
        #expect(watch.timeout == .seconds(3600))
        #expect(request(#"{"item":2,"intent":"wait_for_load","condition":"quiet","seconds":30}"#) != nil)
        for bad in [#"{"condition":"change","seconds":3601}"#, #"{"condition":"change","seconds":0}"#,
                    #"{"condition":"quiet","seconds":2,"quiet_seconds":2}"#,
                    #"{"condition":"change","seconds":5,"quiet_seconds":1}"#,
                    #"{"condition":"change","seconds":3,"x":1}"#,
                    #"{"condition":"quiet","seconds":5,"x":0,"y":5,"width":2.5,"height":5}"#,
                    #"{"condition":"done","seconds":3}"#] {
            #expect(request(bad) == nil)
        }
        let size = CGSize(width: 800, height: 500)
        let display = CGRect(x: -1600, y: 80, width: 1600, height: 1000)
        let app = CGRect(x: -1500, y: 100, width: 400, height: 400)
        #expect(watch.region(preview: size, display: display, window: app) == CGRect(x: 50, y: 10, width: 200, height: 200))
        let crop = try #require(request(#"{"condition":"quiet","seconds":6,"x":50,"y":10,"width":15,"height":10}"#))
        #expect(crop.region(preview: size, display: display, window: app) == crop.area)
        #expect(crop.region(preview: size, display: display, window: app.offsetBy(dx: 2, dy: 0)) == nil)
    }

    @Test func onlyFreshSamplesCanSignalChangeOrQuiet() async throws {
        let dark = try ControlSelfTest.grey(0.1).image
        let light = try ControlSelfTest.grey(0.8).image
        #expect(await ScreenWait.differs(dark, light))
        #expect(await ScreenWait.differs(light, light) == false)
        let start = ContinuousClock.now
        var timeline = ScreenWait.Timeline(quiet: .seconds(1))
        func sample(_ ms: Int, changed: Bool = false) -> ScreenWait.Result? {
            timeline.sample(changed: changed, at: start + .milliseconds(ms))
        }
        #expect(sample(0) == nil)
        #expect(sample(500, changed: true) == nil)
        #expect(sample(1100) == nil)
        #expect(sample(10000) == nil)
        #expect(sample(10500) == nil)
        #expect(sample(11000) == .quiet)
        timeline = ScreenWait.Timeline(quiet: nil)
        #expect(sample(0) == nil)
        #expect(sample(500, changed: true) == .changed)
    }

    @Test func pendingScreenWaitWakesForStopCorrectionOrDeadline() async {
        for reason in ["stop", "correction", "timeout"] {
            var interrupted = false
            let start = ContinuousClock.now
            let task = Task { @MainActor in
                await ScreenWait.bounded(until: start + (reason == "timeout" ? .milliseconds(80) : .seconds(3600)),
                                         interrupted: { interrupted }, status: { _ in }) {
                    try await Task.sleep(for: .seconds(3))
                    return .changed
                }
            }
            try? await Task.sleep(for: .milliseconds(15))
            if reason == "stop" { task.cancel() }
            if reason == "correction" { interrupted = true }
            let result = await task.value
            #expect(result == (reason == "timeout" ? .timeout : .interrupted))
            #expect(ContinuousClock.now - start < .seconds(2))
        }
    }
}
