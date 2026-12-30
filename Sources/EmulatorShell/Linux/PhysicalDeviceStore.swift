import Foundation
import Observation

/// What adb is connected to. For now only so that emulators on other computers are kept connected here.
@MainActor
@Observable
final class PhysicalDeviceStore {
    struct Remote: Equatable { let id: String, name: String, host: String }

    private(set) var states: [String: String] = [:]
    @ObservationIgnored private var remotes: [String: Remote] = [:]

    init() {
        Task { [weak self] in
            while let self {
                if Adb.isInstalled, let output = try? await Adb.text(["devices"], timeout: .seconds(10)) {
                    let states = Dictionary(output.split(whereSeparator: \.isNewline).dropFirst().compactMap { line -> (String, String)? in
                        let fields = line.split(separator: "\t")
                        return fields.count == 2 ? (String(fields[0]), String(fields[1])) : nil
                    }, uniquingKeysWith: { $1 })
                    if states != self.states { self.states = states }
                }
                try? await Task.pause(for: .seconds(2))
            }
        }
    }

    func adbState(of serial: String) -> String? { states[serial] }
    func setRemote(_ remote: Remote?, serial: String) { remotes[serial] = remote }
    func closeSession(_ id: String) {}
    /// The serial adb knows an emulator on another computer by.
    func serial(ofRemote id: String) -> String? { remotes.first { $0.value.id == id }?.key }
}
