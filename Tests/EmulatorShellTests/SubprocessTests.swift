import Foundation
import Testing
@testable import EmulatorShell

@Suite(.serialized) struct SubprocessTests {
    private let shell = URL(fileURLWithPath: "/bin/sh")

    @Test func returnsAllOutput() async throws {
        let output = try await Subprocess.run(shell, ["-c", "cat; head -c 300000 /dev/zero"], name: "sh", input: Data("abc".utf8))
        #expect(output.count == 300_003)
        #expect(output.prefix(3) == Data("abc".utf8))
    }

    @Test func tellsWhyItFailed() async {
        do {
            _ = try await Subprocess.run(shell, ["-c", "echo no such thing >&2; exit 3"], name: "sh")
            Issue.record("did not fail")
        } catch { #expect(error.localizedDescription == "no such thing") }
    }

    /// Each command once left its pipes open, until after an hour the app could open nothing more.
    @Test func closesItsPipes() async throws {
        func open() -> Int { (0..<1024).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
        _ = try await Subprocess.run(shell, ["-c", "echo"], name: "sh")
        let before = open()
        for _ in 0..<40 { _ = try await Subprocess.run(shell, ["-c", "echo; echo >&2"], name: "sh") }
        // Other tests open some of their own meanwhile, but those go again; what is leaked stays.
        for _ in 0..<50 where open() >= before + 30 { try await Task.pause(for: .milliseconds(100)) }
        #expect(open() < before + 30)
    }
}
