import Foundation
import Testing
@testable import Wingsuit

extension AllChecks {
    @Suite @MainActor struct ScreenChangesChecks {
        @Test func requiresExplicitOptInAndDisplayScope() throws {
            let suite = "Wingsuit.ChangeFixture." + UUID().uuidString
            let defaults = try #require(FixtureDefaults.suite(suite))
            defer { FixtureDefaults.remove(defaults, suite: suite) }
            #expect(!ScreenChanges.enabled(in: defaults))
            defaults.set(true, forKey: ScreenChanges.enabledKey)
            #expect(ScreenChanges.enabled(in: defaults))
            defaults.set(true, forKey: ScreenEyes.frontAppOnlyKey)
            #expect(!ScreenChanges.enabled(in: defaults))
        }

        @Test func idleRequiresLiveEvidenceAfterAnAction() {
            let start = ContinuousClock.now
            var timeline = ScreenActivity()
            timeline.record(changed: false, at: start)
            #expect(timeline.decision(since: start, now: start + .milliseconds(100)) == .fallback)
            timeline.record(changed: true, at: start + .milliseconds(110))
            let action = start + .milliseconds(200)
            #expect(timeline.decision(since: action, now: action + .milliseconds(55)) == .fallback)
            timeline.record(changed: false, at: action + .milliseconds(60))
            #expect(timeline.decision(since: action, now: action + .milliseconds(61)) == .wait)
            #expect(timeline.decision(since: action, now: action + .milliseconds(70)) == .settled)
        }

        @Test func motionRestartsQuietPeriodWithoutExtendingDeadline() {
            var timeline = ScreenActivity()
            let start = ContinuousClock.now
            timeline.record(changed: true, at: start)
            timeline.record(changed: true, at: start + .milliseconds(60))
            timeline.record(changed: false, at: start + .milliseconds(85))
            #expect(timeline.decision(since: start, now: start + .milliseconds(100)) == .wait)
            #expect(timeline.decision(since: start, now: start + .milliseconds(130)) == .settled)
            timeline.record(changed: true, at: start + .milliseconds(140))
            #expect(timeline.decision(since: start, now: start + .milliseconds(160)) == .fallback)
        }

        @Test func inactiveStreamAlwaysFallsBack() async {
            let changes = ScreenChanges()
            #expect(await changes.waitUntilSettled() == false)
            changes.stop()
            changes.stop()
            #expect(await changes.waitUntilSettled() == false)
        }
    }
}
