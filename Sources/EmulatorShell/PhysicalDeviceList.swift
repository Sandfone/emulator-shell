import Foundation
import Observation

/// The device definition an emulator on another computer was made from, and its display, whose frame this computer may
/// have the artwork for.
struct MirroredModel: Hashable {
    var type: String
    var width: Int
    var height: Int

    /// An AVD of this computer like it, for looking up its frame.
    func avd(id: String, name: String) -> Avd {
        Avd(id: id, folder: FileManager.default.temporaryDirectory, config: [
            "avd.ini.displayname": name, "hw.device.name": type, "hw.lcd.width": String(width), "hw.lcd.height": String(height),
        ])
    }
}

/// A phone or tablet connected over USB or Wi-Fi, as the device manager lists it.
struct PhysicalDevice: Identifiable, Hashable {
    enum State: Hashable {
        /// Authorized and usable.
        case online
        /// Plugged in, waiting for "Allow USB debugging" on the device.
        case unauthorized
        /// adb is still setting up the connection.
        case connecting
        /// A paired Wi-Fi device that is not connected, or a USB device adb reports offline.
        case offline
        /// This computer may not open the USB device (adb's "no permissions").
        case noPermissions
    }

    /// "device:" and the device's serial number (`ro.serialno`), or adb's serial until that is known.
    let id: String
    /// The adb serial to use: the USB one when the device is connected both ways; nil while offline.
    var serial: String?
    /// Every adb serial this device is connected by.
    var serials: [String]
    var state: State
    var isWireless: Bool
    var name: String
    var info: DeviceInfo?
    /// For a paired Wi-Fi device: where it was last reached, and when.
    var address: String?
    /// The mDNS name it is connected by with Wireless debugging, whose port changes each time.
    var service: String?
    var lastSeen: Date?
    var pairedAt: Date?
    /// The user disconnected it, so it stays offline until they connect it again.
    var wasDisconnected = false
    /// The host an emulator on another computer runs on (see `RemoteHostLink`); nil for devices of one's own.
    var remoteHost: String?
    /// Which device that emulator poses as.
    var model: MirroredModel?

    var isOnline: Bool { state == .online && serial != nil }
    /// How it is connected, in a word.
    var link: String { remoteHost ?? (isWireless ? "Wi-Fi" : "USB") }
    /// The adb serials of its Wi-Fi connections.
    var wirelessSerials: [String] { serials.filter(AdbDevice.isWireless) }
}

/// The devices adb knows: following its list, reading each device's details, their options, and connecting them over
/// Wi-Fi. `PhysicalDeviceStore`, one per system, adds what shows them.
@MainActor
@Observable
class PhysicalDeviceList {
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        var url: URL?
        var isError = false
    }

    /// Devices of one's own and the emulators of remote hosts.
    private(set) var devices: [PhysicalDevice] = []
    /// `devices` without the emulators of remote hosts, which are listed under their host.
    var ownDevices: [PhysicalDevice] { devices.filter { $0.remoteHost == nil } }
    private(set) var adbInstalled = Adb.isInstalled
    /// Installing platform-tools, 0...1.
    private(set) var installProgress: Double?
    /// A device being switched to Wi-Fi, reconnected or the like, by id.
    private(set) var busy: Set<String> = []
    var toast: Toast?
    /// Shown as the manager's alert.
    @ObservationIgnored var onError: ((String) -> Void)?

    @ObservationIgnored private var adbDevices: [AdbDevice] = []
    /// adb's latest list, with the devices `adbDevices` leaves out.
    private var adbReport: [AdbDevice] = []
    /// Connections being closed, by adb serial: no longer listed, though adb may still report them.
    @ObservationIgnored private var closing: Set<String> = []
    /// An emulator on a remote host, as its adb connection here is listed.
    struct Remote: Equatable {
        let id: String
        let name: String
        let host: String
        var model: MirroredModel?
    }

    /// The remote emulators, by adb serial (a forwarded port here).
    private var remotes: [String: Remote] = [:]
    @ObservationIgnored private var isPairing = false
    @ObservationIgnored private var infos: [String: DeviceInfo] = [:]
    @ObservationIgnored private var fetching: Set<String> = []
    @ObservationIgnored private var tracker: AdbDeviceTracker?
    private static let pairedKey = "pairedDevices"
    private static let keptAwayKey = "keptAwayDevices"
    /// `EMULATOR_SHELL_MIRROR_EMULATORS=1` lists emulators here too (scrcpy works with them), for trying the
    /// physical-device features without a phone.
    private static let listsEmulators = ProcessInfo.processInfo.environment["EMULATOR_SHELL_MIRROR_EMULATORS"] == "1"

    init() {
        startTracking()
    }

    // MARK: - For the subclass

    /// The list may have changed.
    func devicesChanged() {}
    /// Closes the device's window, if it has one.
    func closeSession(_ id: String) {}

    // MARK: - Device list

    private func startTracking() {
        adbInstalled = Adb.isInstalled
        guard adbInstalled, tracker == nil else { return }
        let tracker = AdbDeviceTracker { [weak self] devices in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adbChanged(devices) } }
        }
        self.tracker = tracker
        tracker.start()
        rebuild()
    }

    func stopTracking() {
        tracker?.stop()
        tracker = nil
    }

    /// Another SDK, and with it another adb, is in use.
    func sdkChanged() {
        stopTracking()
        startTracking()
        if !adbInstalled { adbChanged([]) }
    }

    private func adbChanged(_ list: [AdbDevice]) {
        adbReport = list
        adbDevices = withoutKeptAway(list.filter { !$0.isEmulator || Self.listsEmulators })
        let online = Set(adbDevices.filter { $0.state == "device" }.map(\.serial))
        infos = infos.filter { online.contains($0.key) }
        for device in adbDevices where device.state == "device" && infos[device.serial] == nil {
            fetchInfo(device.serial)
        }
        rebuild()
    }

    /// Names the remote emulator behind an adb serial, or with nil makes it a device like any other.
    func setRemote(_ remote: Remote?, serial: String) {
        guard remotes[serial] != remote else { return }
        remotes[serial] = remote
        rebuild()
    }

    func adbState(of serial: String) -> String? { adbReport.first { $0.serial == serial }?.state }

    /// The serial adb knows an emulator on another computer by.
    func serial(ofRemote id: String) -> String? { remotes.first { $0.value.id == id }?.key }

    /// Drops dead connections to these ports of this Mac that no remote emulator is reached by.
    func disconnectStale(ports: ClosedRange<Int>) {
        for device in adbReport where device.state == "offline" && remotes[device.serial] == nil {
            let parts = device.serial.split(separator: ":")
            guard parts.count == 2, parts[0] == "127.0.0.1", let port = Int(parts[1]), ports.contains(port) else { continue }
            Adb.disconnectLater(device.serial)
        }
    }

    private func fetchInfo(_ serial: String) {
        guard !fetching.contains(serial) else { return }
        fetching.insert(serial)
        Task {
            defer { fetching.remove(serial) }
            for attempt in 0..<3 {
                do {
                    let info = try await DeviceInfo.read(serial: serial)
                    guard adbDevices.contains(where: { $0.serial == serial && $0.state == "device" }) else { return }
                    infos[serial] = info
                    rebuild()
                    return
                } catch {
                    Log.error("cannot read \(serial)'s details (attempt \(attempt + 1)): \(error)")
                    try? await Task.pause(for: .seconds(1))
                }
            }
        }
    }

    /// Reads a device's details again, e.g. its battery while its detail pane is shown.
    func refreshInfo(_ id: String) async {
        guard let serial = device(id)?.serial, let info = try? await DeviceInfo.read(serial: serial) else { return }
        infos[serial] = info
        rebuild()
    }

    func device(_ id: String) -> PhysicalDevice? {
        devices.first { $0.id == id }
    }

    /// One row per device: a device connected over both USB and Wi-Fi is the same serial number twice.
    private func rebuild() {
        // Only a Wi-Fi connection joins a USB one of the same serial number: some cheap devices share one
        // ("0123456789ABCDEF"), and two cables are two devices.
        var groups: [String: [AdbDevice]] = [:]
        var order: [String] = []
        var cabled: [String: String] = [:]
        for device in adbDevices.sorted(by: { !$0.isWireless && $1.isWireless }) {
            let serialNumber = infos[device.serial]?.serialNumber
            let key: String
            if let remote = remotes[device.serial] {
                key = String(remote.id.dropFirst("device:".count))
            } else if !device.isWireless {
                key = device.serial
                if let serialNumber, cabled[serialNumber] == nil { cabled[serialNumber] = key }
            } else {
                key = serialNumber.flatMap { cabled[$0] } ?? serialNumber ?? device.serial
            }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(device)
        }
        var paired = pairedDevices
        // Entries made for emulators before these were told apart from devices stand for no one device.
        let shared = paired.keys.filter(DeviceInfo.isEmulatorSerial)
        for key in shared { paired[key] = nil }
        var pairedChanged = !shared.isEmpty
        var list: [PhysicalDevice] = []
        for key in order {
            let members = groups[key] ?? []
            let usable = members.filter { $0.state == "device" }
            let primary = usable.first { !$0.isWireless } ?? usable.first ?? members[0]
            let info = infos[primary.serial]
            let state: PhysicalDevice.State
            switch primary.state {
            case "device": state = info == nil ? .connecting : .online
            case "unauthorized": state = .unauthorized
            case "authorizing", "connecting": state = .connecting
            case "no permissions": state = .noPermissions
            default: state = .offline
            }
            let remote = remotes[primary.serial]
            let name = remote?.name ?? info?.marketName ?? (state == .unauthorized ? "未授权的设备" : primary.model ?? primary.serial)
            var device = PhysicalDevice(id: "device:" + key, serial: primary.state == "device" ? primary.serial : nil,
                                        serials: members.map(\.serial), state: state, isWireless: primary.isWireless,
                                        name: name, info: info)
            device.remoteHost = remote?.host
            device.model = remote?.model
            let wireless = usable.filter(\.isWireless)
            if remote == nil, !wireless.isEmpty, let serialNumber = info?.serialNumber {
                // Remembered so the device stays listed while it is away, and can be reached again.
                var entry = paired[serialNumber] ?? [:]
                entry["name"] = name
                for connection in wireless {
                    entry[AdbDevice.isService(connection.serial) ? "service" : "address"] = connection.serial
                }
                entry["disconnected"] = nil
                entry["lastSeen"] = Date().timeIntervalSince1970
                if entry["pairedAt"] == nil { entry["pairedAt"] = Date().timeIntervalSince1970 }
                paired[serialNumber] = entry
                pairedChanged = true
            }
            if let entry = info?.serialNumber.flatMap({ paired[$0] }) {
                device.address = entry["address"] as? String
                device.service = entry["service"] as? String
                device.pairedAt = (entry["pairedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            }
            list.append(device)
        }
        let present = Set(list.compactMap { $0.info?.serialNumber } + order)
        for (serialNumber, entry) in paired where !present.contains(serialNumber) {
            list.append(PhysicalDevice(
                id: "device:" + serialNumber, serial: nil, serials: [], state: .offline, isWireless: true,
                name: entry["name"] as? String ?? serialNumber, info: nil, address: entry["address"] as? String,
                service: entry["service"] as? String, lastSeen: (entry["lastSeen"] as? Double).map(Date.init(timeIntervalSince1970:)),
                pairedAt: (entry["pairedAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                wasDisconnected: entry["disconnected"] as? Bool ?? false))
        }
        if pairedChanged { pairedDevices = paired }
        let rank: (PhysicalDevice) -> Int = {
            switch $0.state {
            case .online: 0
            case .connecting, .unauthorized, .noPermissions: 1
            case .offline: 2
            }
        }
        list.sort { rank($0) != rank($1) ? rank($0) < rank($1) : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if list != devices { devices = list }
        devicesChanged()
    }

    private var pairedDevices: [String: [String: Any]] {
        get { UserDefaults.standard.dictionary(forKey: Self.pairedKey) as? [String: [String: Any]] ?? [:] }
        set { UserDefaults.keep(newValue, forKey: Self.pairedKey) }
    }

    /// mDNS names of the devices the user disconnected or forgot. adb connects to every device it is paired with
    /// whenever that device announces itself (Wireless debugging turned on, a new port, adb's server started),
    /// and cannot be told to leave one alone, so the app disconnects these again. `ip:port` connections are not
    /// kept here: adb does not make those by itself, and the address may be another device's tomorrow.
    private var keptAway: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.keptAwayKey) ?? []) }
        set { UserDefaults.keep(newValue.sorted(), forKey: Self.keptAwayKey) }
    }

    /// `list` without the connections being closed and the kept-away devices, which are disconnected if adb
    /// brought them back.
    private func withoutKeptAway(_ list: [AdbDevice]) -> [AdbDevice] {
        let away = keptAway
        return list.filter { device in
            let serial = device.serial
            if closing.contains(serial) { return false }
            guard away.contains(serial) else { return true }
            // Whether this is the device being paired is known once that is done.
            guard !isPairing else { return false }
            // However often it comes back: adb may connect several times within seconds as a device announces
            // itself, which looks no different from someone connecting it in Android Studio or a terminal.
            Log.info("\(serial) came back by itself; disconnecting it")
            closing.insert(serial)
            Task {
                do { try await close(serial) } catch { Log.error("cannot disconnect \(serial): \(error)") }
            }
            return false
        }
    }

    /// Disconnects one connection, which is in `closing` until adb's list has caught up. One that cannot be
    /// disconnected is listed again.
    private func close(_ serial: String) async throws {
        defer {
            closing.remove(serial)
            adbChanged(adbReport)
        }
        do {
            try await Adb.disconnect(serial)
        } catch {
            allowBack([serial])
            throw error
        }
        try? await Task.pause(for: .seconds(1))
    }

    // MARK: - Options

    /// The options as chosen, whether the device can do them or not.
    func savedOptions(for id: String) -> ScrcpyStream.Options {
        var options = ScrcpyStream.Options()
        let saved = UserDefaults.standard.dictionary(forKey: "mirror.\(id)") ?? [:]
        if let value = saved["maxSize"] as? Int { options.maxSize = value }
        if let value = saved["bitRate"] as? Int { options.bitRate = value }
        if let value = saved["audio"] as? Bool { options.audio = value }
        if let value = saved["stayAwake"] as? Bool { options.stayAwake = value }
        if let value = saved["showTouches"] as? Bool { options.showTouches = value }
        if let value = saved["clipboardSync"] as? Bool { options.clipboardSync = value }
        return options
    }

    func options(for id: String) -> ScrcpyStream.Options {
        var options = savedOptions(for: id)
        // Sound needs Android 11; asking an older device only opens a socket it reports disabled on.
        if (device(id)?.info?.sdk ?? 0) < 30 { options.audio = false }
        options.audioFromApps = device(id)?.remoteHost != nil && (device(id)?.info?.sdk ?? 0) >= 33
        return options
    }

    func setOptions(_ options: ScrcpyStream.Options, for id: String) {
        UserDefaults.keep([
            "maxSize": options.maxSize, "bitRate": options.bitRate, "audio": options.audio,
            "stayAwake": options.stayAwake, "showTouches": options.showTouches, "clipboardSync": options.clipboardSync,
        ], forKey: "mirror.\(id)")
    }

    // MARK: - Connections

    private func run(_ id: String, _ what: String, _ body: @escaping (PhysicalDevice) async throws -> Void) {
        guard let device = device(id), !busy.contains(id) else { return }
        busy.insert(id)
        Task {
            defer { busy.remove(id) }
            do { try await body(device) } catch { onError?("\(what)没有完成：\(error.localizedDescription)") }
        }
    }

    /// `adb tcpip` and `adb connect`: the device can then be unplugged.
    func switchToWireless(_ id: String) {
        run(id, "切换为无线连接") { device in
            guard let serial = device.serial else { return }
            let address = try await Adb.switchToWireless(serial: serial)
            self.toast = Toast(text: "已通过 Wi-Fi 连接（\(address)），可以拔掉数据线了")
        }
    }

    func reconnect(_ id: String) {
        run(id, "重新连接") { device in
            if let serial = device.serial ?? device.serials.first {
                _ = try await Adb.text(["reconnect"], serial: serial, timeout: .seconds(10))
                return
            }
            // By its mDNS name if it is on the network with Wireless debugging, else where it was last reached.
            let prefix = "adb-\(id.dropFirst("device:".count))-"
            let services = (try? await Adb.mdnsServices())?.filter(\.isConnect).map { "\($0.name).\($0.type)" } ?? []
            guard let target = services.first(where: { $0 == device.service }) ?? services.first(where: { $0.hasPrefix(prefix) })
                ?? device.address else {
                throw ShellError("在局域网里没有找到这台设备。请确认它和\(HostPlatform.computer)连着同一个 Wi-Fi，并且打开了“无线调试”。")
            }
            self.allowBack([target, device.service].compactMap { $0 })
            try await Adb.connect(target)
        }
    }

    /// Pairs with a device over Wi-Fi. adb then connects to it, also if it was disconnected or forgotten before.
    func pair(address: String, code: String) async throws {
        isPairing = true
        defer {
            isPairing = false
            adbChanged(adbReport)
        }
        guard let service = try await Adb.pair(address: address, code: code) else { return }
        allowBack([service])
        Task {
            // adb connects as the device announces itself, which one that has been on the network all along
            // may not do again.
            try? await Task.pause(for: .seconds(3))
            if !adbReport.contains(where: { $0.serial == service }) { try? await Adb.connect(service) }
        }
    }

    /// The devices with these mDNS names may be connected again.
    func allowBack(_ services: [String]) {
        keptAway.subtract(services)
    }

    /// Closes a device's Wi-Fi connections and keeps adb from bringing them back by itself; the device stays
    /// listed, to be connected again.
    func disconnect(_ id: String) {
        guard let device = device(id), !busy.contains(id) else { return }
        if let serialNumber = serialNumber(of: device), var entry = pairedDevices[serialNumber] {
            entry["disconnected"] = true
            pairedDevices[serialNumber] = entry
        }
        closeWireless(device)
    }

    /// Forgets a Wi-Fi device: it is disconnected, no longer listed while away and no longer connected
    /// automatically. The device still trusts this computer; only its own Wireless debugging settings can end that.
    func forget(_ id: String) {
        guard let device = device(id), !busy.contains(id) else { return }
        if let serialNumber = serialNumber(of: device) { pairedDevices[serialNumber] = nil }
        // Its window would wait for it to come back.
        if device.serials.allSatisfy(AdbDevice.isWireless) { closeSession(id) }
        closeWireless(device)
    }

    /// The key of a device's `pairedDevices` entry.
    private func serialNumber(of device: PhysicalDevice) -> String? {
        device.info?.serialNumber ?? (device.serial == nil ? String(device.id.dropFirst("device:".count)) : nil)
    }

    private func closeWireless(_ device: PhysicalDevice) {
        let serials = device.wirelessSerials
        keptAway.formUnion((serials + [device.service].compactMap { $0 }).filter(AdbDevice.isService))
        closing.formUnion(serials)
        run(device.id, "断开连接") { _ in
            var failure: Error?
            for serial in serials {
                do { try await self.close(serial) } catch { failure = error }
            }
            if let failure { throw failure }
        }
        adbChanged(adbReport)
    }

    func reboot(_ id: String) {
        run(id, "重启设备") { device in
            guard let serial = device.serial else { return }
            _ = try await Adb.text(["reboot"], serial: serial, timeout: .seconds(15))
        }
    }

    /// `sdkmanager --install platform-tools`, for an SDK without adb.
    func installPlatformTools() {
        guard installProgress == nil else { return }
        installProgress = 0
        Task {
            defer { installProgress = nil }
            do {
                _ = try await Sdk.run("sdkmanager", ["--install", "platform-tools"], input: String(repeating: "y\n", count: 4)) { line in
                    guard let range = line.range(of: #"[0-9]+(?=%)"#, options: .regularExpression), let percent = Double(line[range]) else { return }
                    Task { @MainActor in self.installProgress = percent / 100 }
                }
            } catch {
                onError?("无法安装 Platform-Tools：\(error.localizedDescription)")
            }
            startTracking()
        }
    }
}
