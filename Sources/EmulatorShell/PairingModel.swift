import Foundation
import Observation

/// Pairing a device over Wi-Fi (Android 11+), as Android Studio does: the device scans a QR code naming a
/// service and its password, then offers that service on the network (mDNS `_adb-tls-pairing._tcp`), and
/// `adb pair` completes it; or the device shows a six-digit code for a service it offers. Once paired, adb
/// connects to it by itself and it shows up with the other devices.
@MainActor
@Observable
final class PairingModel {
    enum Mode: Hashable { case qr, code }
    enum Phase: Equatable { case waiting, pairing, paired(String), failed(String) }

    var mode: Mode = .qr
    private(set) var phase: Phase = .waiting
    /// Devices showing a pairing code, for the code tab.
    private(set) var pairingServices: [Adb.MdnsService] = []
    var selected: Adb.MdnsService?
    var code = ""
    private(set) var mdnsProblem: String?

    let serviceName = "emulator-shell-" + String(Int.random(in: 100_000...999_999))
    let password = String((0..<10).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! })
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let phones: PhysicalDeviceStore

    init(phones: PhysicalDeviceStore) { self.phones = phones }

    /// What the QR code says.
    var qrText: String { "WIFI:T:ADB;S:\(serviceName);P:\(password);;" }

    /// Watches the network for the device until the sheet closes.
    func start() {
        task?.cancel()
        task = Task { [weak self] in
            if let check = try? await Adb.text(["mdns", "check"], timeout: .seconds(10)), check.contains("unavailable") {
                self?.mdnsProblem = "adb 的局域网发现（mDNS）不可用，配对需要它。更新 Platform-Tools 后再试。"
            }
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.pause(for: .seconds(1))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func poll() async {
        guard let services = try? await Adb.mdnsServices() else { return }
        let pairing = services.filter(\.isPairing)
        pairingServices = pairing.filter { $0.name != serviceName }
        if let selected, !pairingServices.contains(selected) { self.selected = nil }
        if selected == nil, pairingServices.count == 1 { selected = pairingServices.first }
        // The device that scanned the QR code offers the service named in it.
        if mode == .qr, phase == .waiting, let service = pairing.first(where: { $0.name == serviceName }) {
            await pair(service, code: password)
        }
    }

    func pairWithCode() {
        guard let selected, code.count == 6 else { return }
        Task { await pair(selected, code: code) }
    }

    private func pair(_ service: Adb.MdnsService, code: String) async {
        phase = .pairing
        do {
            try await phones.pair(address: service.address, code: code)
            phase = .paired(service.host)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func retry() {
        phase = .waiting
        code = ""
    }
}
