import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func directionalPlaybackOnlyNarrowsAProvenClickOrKey() {
        typealias Gate = ConsequenceGate
        let space = Gate.shortcut("space", flags: [], activation: .playback)
        for (title, intended, opposite) in [(" Play ", "play", "pause"), ("PAUSE", "pause", "play")] {
            let button = Executor.Element(role: "AXButton", label: title, enabled: true, structure: .pressButton)
            #expect(Gate.decide(Gate.click(button, effect: intended)) == .allow)
            #expect(Gate.decide(Gate.playback(space, effect: intended, title: title)) == .allow)
            for input in [Gate.click(button, effect: opposite), Gate.playback(space, effect: opposite, title: title)] {
                #expect(Gate.decide(input) == .block)
                #expect(Gate.playbackConflict(input, effect: opposite)?.contains("No input posted") == true)
            }
        }
        let toggle = Executor.Element(role: "AXButton", label: "Play/Pause", enabled: true, structure: .pressButton)
        #expect(Gate.decide(Gate.click(toggle, effect: "pause")) == .allow)
        #expect(Gate.decide(Gate.playback(space, effect: "play", title: nil)) == .allow)
        #expect(Gate.decide(Gate.playback(space, effect: "pause", title: "Play/Pause")) == .allow)
        let unverified = Gate.shortcut("space", flags: [])
        #expect(Gate.decide(Gate.playback(unverified, effect: "pause", title: "Pause")) == .allow)
        for label in ["Pause", "Search"] {
            let hit = Executor.Element(role: "AXButton", label: label, enabled: true)
            #expect(Gate.click(hit, effect: "pause").target != .playback)
        }
        for label in ["Send", "Delete", "Buy now"] {
            let hit = Executor.Element(role: "AXButton", label: label, enabled: true)
            #expect(Gate.decide(Gate.click(hit, effect: "pause")) != .allow)
        }
    }

}
