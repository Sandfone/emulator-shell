import Foundation
import Testing
@testable import EmulatorShell

@Suite struct ForwarderTests {
    @Test func dropsWhatTheAppSetsItself() {
        #expect(EmulatorForwarder.forwardable(["-netdelay", "none", "-grpc", "8554", "-gpu", "auto", "-qt-hide-window", "-grpc-use-token", "-idle-grpc-timeout", "300", "-wipe-data"])
            == ["-netdelay", "none", "-wipe-data"])
    }

    @Test func restartsWithoutWiping() {
        #expect(EmulatorForwarder.again(["-wipe-data", "-netspeed", "lte"]) == ["-netspeed", "lte"])
    }

    @Test func seesWhoChoosesTheSound() {
        #expect(EmulatorForwarder.choosesAudio(["-no-audio"]) && EmulatorForwarder.choosesAudio(["-audio", "none"]))
        #expect(!EmulatorForwarder.choosesAudio(["-allow-host-audio"]))
    }

    #if os(Linux)
    /// Runs the script between two stand-ins that print what they were given.
    @Test func sendsOnlyDevicesToTheApp() throws {
        let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent("forwarder \(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func write(_ name: String, _ text: String) throws -> String {
            let path = folder.appendingPathComponent(name).path
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        let app = try write("the app", "#!/bin/bash\nprintf '[%s]' app \"$@\"\n")
        _ = try write("emulator.real", "#!/bin/bash\nprintf '[%s]' real \"$@\"\n")
        let forwarder = try write("emulator", EmulatorForwarder.script(opening: app))
        // Launchers may come by a link.
        let link = folder.appendingPathComponent("link").path
        try fm.createSymbolicLink(atPath: link, withDestinationPath: forwarder)

        func run(_ arguments: [String], by path: String? = nil, _ environment: [String: String] = [:]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path ?? forwarder)
            process.arguments = arguments
            process.environment = ["HOME": folder.path, "PATH": "/usr/bin:/bin"].merging(environment) { $1 }
            process.standardOutput = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: output, as: UTF8.self)
        }
        #expect(try run(["-avd", "Pixel_9", "-netdelay", "none"]) == "[app][Pixel_9][-netdelay][none]")
        #expect(try run(["-netspeed", "full", "@Pixel_9", "-prop", "a=b c"], by: link) == "[app][Pixel_9][-netspeed][full][-prop][a=b c]")
        #expect(try run(["@Pixel_9", "-qemu", "-version"]) == "[app][Pixel_9][-qemu][-version]")
        #expect(try run(["@Pixel_9"]) == "[app][Pixel_9]")
        for others in [["-list-avds"], ["-version"], ["-help-all"], ["-accel-check"], ["-avd", "Pixel_9", "-no-window", "-no-audio"], ["-avd"], []] {
            #expect(try run(others) == (["real"] + others).map { "[\($0)]" }.joined())
        }
        #expect(try run(["@Pixel_9"], [EmulatorForwarder.passThroughVariable: "1"]) == "[real][@Pixel_9]")
        let log = try String(contentsOf: folder.appendingPathComponent(HostPlatform.logFile).deletingLastPathComponent().appendingPathComponent("EmulatorShell-forwarder.log"), encoding: .utf8)
        #expect(log.contains(" -avd Pixel_9 -netdelay none\n"))
        // Without the app everything goes to the original.
        try fm.removeItem(atPath: app)
        #expect(try run(["@Pixel_9"]) == "[real][@Pixel_9]")
    }
    #endif
}
