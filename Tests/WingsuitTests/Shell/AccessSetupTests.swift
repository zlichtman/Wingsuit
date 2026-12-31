import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func setupOnlyOnFirstMainAttachment() throws {
        let suite = "Wingsuit.AccessSetup.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1",
                                 model: "fixture", source: "LM Studio")
        let model = SettingsModel(defaults: defaults)
        var requests = 0
        model.onAllowScreen = { requests += 1 }
        model.onAllowMicrophone = { requests += 1 }
        model.onAllowControl = { requests += 1 }
        #expect(!model.beginAccessSetup(firstModel: true))
        model.choice = choice
        #expect(model.beginAccessSetup(firstModel: true))
        #expect(!model.beginAccessSetup(firstModel: true))
        #expect(requests == 0)
        choice.save(to: defaults)
        let restored = SettingsModel(defaults: defaults)
        restored.choice = ModelChoice.load(from: defaults)
        #expect(restored.choice == choice)
        let firstModel = restored.choice == nil
        #expect(!restored.beginAccessSetup(firstModel: firstModel))
        #expect(!restored.reviewingAccess)
    }

    @Test func setupFollowsAccessChangesWithoutPrompting() throws {
        let suite = "Wingsuit.AccessModes.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let model = SettingsModel(defaults: defaults)
        var requested = false
        model.onAllowScreen = { requested = true }
        model.onAllowMicrophone = { requested = true }
        model.onAllowControl = { requested = true }
        for mode in ControlSetting.allCases {
            model.control = mode
            for screen in [false, true] {
                for control in [false, true] {
                    for mic in [false, true] {
                        model.updatePermissions(screen: screen, control: control, microphone: mic)
                        let missing = mode == .active ? !screen || !control : mode == .practice && !screen
                        #expect(model.needsMacAccess == missing)
                        #expect(model.microphoneAllowed == mic)
                        #expect(model.control == mode)
                    }
                }
            }
        }
        #expect(!requested)
    }

    @Test func setupCanContinueWithoutGrantingPermissions() throws {
        let suite = "Wingsuit.AccessSkip.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let model = SettingsModel(defaults: defaults)
        var selected: [ControlSetting] = []
        var dismissals = 0
        model.onControl = { selected.append($0) }
        model.onContinueSetup = { dismissals += 1 }
        model.continueSetup(chatOnly: true)
        #expect(selected.isEmpty && dismissals == 0)
        model.reviewingAccess = true
        model.busyWithTask = true
        model.continueSetup(chatOnly: true)
        #expect(selected.isEmpty && dismissals == 0)
        model.busyWithTask = false
        model.continueSetup(chatOnly: true)
        #expect(selected == [.off] && dismissals == 1)
        model.control = .practice
        model.updatePermissions(screen: true, control: false, microphone: false)
        model.continueSetup(chatOnly: false)
        #expect(selected == [.off] && dismissals == 2)
        #expect(!model.microphoneAllowed && !model.controlAllowed)
    }
}
