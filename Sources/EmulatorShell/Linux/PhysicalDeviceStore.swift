import Foundation
import Observation

/// Phones and tablets, and the emulators of other computers adb is connected to. Their windows are the main window's.
@MainActor
@Observable
final class PhysicalDeviceStore: PhysicalDeviceList {
    @ObservationIgnored var onCloseSession: ((String) -> Void)?
    override func closeSession(_ id: String) { onCloseSession?(id) }
}
