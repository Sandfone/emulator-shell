#if os(macOS)
import Foundation
import Testing
@testable import EmulatorShell

@Suite struct StartWatchTests {
    /// How many of the states, one a second, are waited through, and whether it runs at the end.
    private func follow(_ states: [StartWatch.State], step: TimeInterval = 1) -> (waited: Int, running: Bool) {
        let start = Date()
        var watch = StartWatch(at: start)
        for (index, state) in states.enumerated() where !watch.goesOn(state, at: start.addingTimeInterval(Double(index) * step)) { return (index, false) }
        return (states.count, watch.isRunning)
    }

    @Test func waitsForTheBoot() {
        #expect(follow([.stopped, .stopped, .starting, .starting, .running]) == (5, true))
        #expect(follow([.stopped, .starting, .unknown, .unknown, .running]) == (5, true))
    }

    @Test func endsWithTheEmulator() {
        #expect(follow([.starting, .stopped, .running]).waited == 1)
        #expect(follow([.running, .over, .running]).waited == 1)
    }

    @Test func givesUpOnOneThatDoesNotStart() {
        #expect(follow(Array(repeating: .stopped, count: 60)).waited == 31)
        #expect(follow(Array(repeating: .starting, count: 60), step: 60).waited == 10)
    }
}
#endif
