import Testing
@testable import EmulatorShell

@Suite struct RestartCountTests {
    @Test func countsNewProcesses() {
        var count = RestartCount()
        for pid in ["", "512\n", "512\n", "", "1666\n", "2500\n"] { count.see(pid) }
        #expect(count.restarts == 2 && !count.isLooping)
        count.see("3327\n")
        #expect(count.isLooping)
    }

    /// One that boots normally, seen before the service runs and with adb's complaints in between.
    @Test func aNormalBootIsNoLoop() {
        var count = RestartCount()
        for output in ["", "", "420\n", "error: device offline", "sh: pidof: not found", "420\n", "420\n"] { count.see(output) }
        #expect(count.restarts == 0)
    }
}
