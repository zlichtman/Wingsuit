import AppKit
import Testing
@testable import Wingsuit

extension AllChecks {
    /// No display capture or permission request. The test frame is a stand-in for the pixels
    /// returned asynchronously by ScreenCaptureKit.
    @Suite struct ScreenshotPrivacyChecks {
        @Test func optInIsSavedSeparatelyFromControl() throws {
            let suite = "Wingsuit.ScreenshotFixture.\(UUID().uuidString)"
            let defaults = try #require(FixtureDefaults.suite(suite))
            defer { FixtureDefaults.remove(defaults, suite: suite) }
            #expect(!ScreenEyes.restrictScreenshots(in: defaults))
            defaults.set(true, forKey: ScreenEyes.frontAppOnlyKey)
            for mode in ControlSetting.allCases {
                defaults.set(mode.rawValue, forKey: "controlSetting")
                #expect(ScreenEyes.restrictScreenshots(in: defaults))
            }
            defaults.set(false, forKey: ScreenEyes.frontAppOnlyKey)
            #expect(!ScreenEyes.restrictScreenshots(in: defaults))
        }

        @Test func requiresTheExactExternalProcess() throws {
            let own: pid_t = 42
            for pid: pid_t? in [nil, -1, 0, own] {
                #expect(throws: ScreenEyes.Problem.self) { try FrontAppTarget(front: pid, own: own) }
            }
            let target = try FrontAppTarget(front: 51, own: own)
            try target.verifyFilter(processes: [51])
            for processes: [pid_t] in [[], [52], [51, 52]] {
                #expect(throws: ScreenEyes.Problem.self) { try target.verifyFilter(processes: processes) }
            }
        }

        @Test func requiresVisibleWindowsOnTheRequestedDisplay() throws {
            let target = try FrontAppTarget(front: 51, own: 42)
            let display = CGRect(x: -1440, y: 120, width: 1440, height: 900)
            let crossDisplay = CGRect(x: -120, y: 200, width: 400, height: 300)
            #expect(target.includes(owner: 51, onScreen: true, window: crossDisplay, display: display))
            #expect(!target.includes(owner: 51, onScreen: false, window: crossDisplay, display: display))
            #expect(!target.includes(owner: 52, onScreen: true, window: crossDisplay, display: display))
            #expect(!target.includes(owner: nil, onScreen: true, window: crossDisplay, display: display))
            #expect(!target.includes(owner: 51, onScreen: true, window: crossDisplay.offsetBy(dx: 120, dy: 0), display: display))
            // The display coordinate system survives filtering, including a display left of the main one.
            let center = CGPoint(x: display.midX, y: display.midY)
            #expect(ScreenEyes.modelPixel(center, displayFrame: display) == CGPoint(x: 720, y: 450))
        }

        @Test func focusRacesAndCaptureFailureDiscardTheFrame() async throws {
            let target = try FrontAppTarget(front: 51, own: 42)
            var front: pid_t? = 51
            var changed = false
            var captures = 0
            func frame(switchTo next: pid_t?, didChange: Bool, fail: Bool = false) async throws -> Int {
                try await ScreenEyes.checkedFrame(validate: {
                    try target.verifyFocus(front: front, changed: changed)
                }, capture: {
                    captures += 1
                    if fail { throw ScreenEyes.Problem.noPicture }
                    front = next
                    changed = didChange
                    return 7
                })
            }

            let stable = try await frame(switchTo: 51, didChange: false)
            #expect(stable == 7)
            front = nil
            let missing = try? await frame(switchTo: 51, didChange: false)
            #expect(missing == nil && captures == 1)
            front = 51
            let switched = try? await frame(switchTo: 52, didChange: false)
            #expect(switched == nil && captures == 2)
            front = 51
            let switchedBack = try? await frame(switchTo: 51, didChange: true)
            #expect(switchedBack == nil && captures == 3)
            changed = false
            let failed = try? await frame(switchTo: 51, didChange: false, fail: true)
            #expect(failed == nil && captures == 4)
        }
    }
}
