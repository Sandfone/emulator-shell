import Testing
@testable import EmulatorShell

@Suite struct LinuxArgumentsTests {
    @Test func onlyNewerImagesGetTheFeatures() {
        func needs(_ folder: String) -> Bool { !EmulatorProcess.linuxArguments(sysdir: "system-images/\(folder)/google_apis/x86_64/").isEmpty }
        for folder in ["android-36", "android-36.1", "android-37.2", "android-canary-20261007", "android-CANARY"] { #expect(needs(folder)) }
        for folder in ["android-24", "android-35", "android-35-ext15"] { #expect(!needs(folder)) }
        #expect(EmulatorProcess.linuxArguments(sysdir: nil).isEmpty)
    }
}
