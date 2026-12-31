import Foundation

/// The device's network as the "More" panel shows it: the guest's own switches, read and changed over adb,
/// and the speed and latency the emulator imposes on its link, through its console (`adb emu network …`).
/// The gRPC API has no network calls.
struct NetworkStatus {
    /// Speed and latency profiles of the emulator console, with what each sets (bits/s down and up, ms
    /// minimum and maximum latency), for reading the current one back from `network status`.
    struct Profile: Identifiable, Hashable {
        let id: String
        let name: String
        let detail: String
        let values: [Int]
    }

    static let speeds = [
        Profile(id: "full", name: "不限速", detail: "以\(HostPlatform.computer)的网络速度", values: [0, 0]),
        Profile(id: "lte", name: "4G LTE", detail: "下行 173 Mbps · 上行 58 Mbps", values: [173_000_000, 58_000_000]),
        Profile(id: "hsdpa", name: "3G HSDPA", detail: "下行 14 Mbps · 上行 5.8 Mbps", values: [13_980_000, 5_760_000]),
        Profile(id: "umts", name: "3G UMTS", detail: "384 kbps", values: [384_000, 384_000]),
        Profile(id: "edge", name: "2G EDGE", detail: "474 kbps", values: [473_600, 473_600]),
        Profile(id: "gprs", name: "2G GPRS", detail: "下行 57.6 kbps · 上行 28.8 kbps", values: [57_600, 28_800]),
        Profile(id: "gsm", name: "GSM", detail: "14.4 kbps", values: [14_400, 14_400]),
    ]

    static let delays = [
        Profile(id: "none", name: "无延迟", detail: "", values: [0, 0]),
        Profile(id: "umts", name: "3G", detail: "35–200 ms", values: [35, 200]),
        Profile(id: "edge", name: "EDGE", detail: "80–400 ms", values: [80, 400]),
        Profile(id: "gsm", name: "GSM", detail: "150–550 ms", values: [150, 550]),
    ]

    enum Transport: String {
        case ethernet = "以太网", wifi = "Wi‑Fi", mobile = "移动网络", other = "已联网"
    }

    var airplane = false
    /// Nil when the device has no Wi‑Fi (or no telephony, for mobile data; or no Ethernet, or an Android
    /// before 14, for Ethernet).
    var wifi: Bool?
    var mobileData: Bool?
    /// Whether the device has an Ethernet network. Android has no command for it, but its Ethernet service
    /// can be told to turn Ethernet off, the one way to take a device on Ethernet (a TV) offline.
    var ethernet: Bool?
    /// What the device's default network goes over; nil when it has none.
    var transport: Transport?
    /// A profile id from `speeds` / `delays`, or nil for values none of them sets.
    var speed: String? = "full"
    var delay: String? = "none"
    var loaded = false

    var summary: String {
        guard loaded else { return "…" }
        if airplane { return "飞行模式" }
        guard let transport else { return "未连接" }
        guard speed != "full" else { return transport.rawValue }
        return Self.speeds.first { $0.id == speed }?.name ?? "限速"
    }

    /// Reads the switches and the default network in one shell round trip.
    static func read(serial: String) async throws -> NetworkStatus {
        let script = [
            "echo airplane=$(cmd connectivity airplane-mode)",
            "echo hasWifi=$(pm has-feature android.hardware.wifi)",
            "echo wifi=$(cmd wifi status 2>/dev/null | head -n 1)",
            "echo hasPhone=$(pm has-feature android.hardware.telephony)",
            "echo data=$(settings get global mobile_data)",
            // `ni{TYPE` in the NetworkAgentInfo of the default network ("Active default network: N") names
            // what it goes over.
            "d=$(dumpsys connectivity 2>/dev/null)",
            "n=$(echo \"$d\" | grep 'Active default network' | head -n 1 | grep -o '[0-9]*$')",
            "echo transport=$(echo \"$d\" | grep \"NetworkAgentInfo{network{$n}\" | grep -o 'ni{[A-Za-z_]*' | head -n 1)",
            "echo hasEthernet=$(pm has-feature android.hardware.ethernet)",
            "echo sdk=$(getprop ro.build.version.sdk)",
            "echo ethernet=$(echo \"$d\" | grep -c 'ni{Ethernet')",
        ].joined(separator: "; ")
        let output = try await Adb.shell(script, serial: serial)
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            values[String(parts[0])] = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        }
        var status = NetworkStatus()
        status.airplane = values["airplane"] == "enabled"
        status.wifi = values["hasWifi"] == "true" ? values["wifi"]?.contains("enabled") == true : nil
        status.mobileData = values["hasPhone"] == "true" ? values["data"] == "1" : nil
        if values["hasEthernet"] == "true", let sdk = values["sdk"].flatMap({ Int($0) }), sdk >= 34 {
            status.ethernet = (values["ethernet"].flatMap { Int($0) } ?? 0) > 0
        }
        status.transport = switch values["transport"]?.dropFirst(3).uppercased() {
        case "ETHERNET": .ethernet
        case "WIFI": .wifi
        case "MOBILE": .mobile
        case .some(let type) where !type.isEmpty: .other
        default: nil
        }

        let console = try await console(["network", "status"], serial: serial)
        func numbers(_ label: String) -> [Int] {
            console.split(whereSeparator: \.isNewline).filter { $0.contains(label) }
                .compactMap { line in line.split(separator: ":").last?.split(separator: " ").first.flatMap { Int($0) } }
        }
        let speed = numbers("speed"), latency = numbers("latency")
        status.speed = speeds.first { $0.values == speed }?.id
        status.delay = delays.first { $0.values == latency }?.id
        status.loaded = true
        return status
    }

    /// A command to the emulator's console; adb signs in with the console's auth token.
    @discardableResult
    static func console(_ arguments: [String], serial: String) async throws -> String {
        let output = try await Adb.text(["emu"] + arguments, serial: serial)
        if let failure = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("KO") }) {
            throw ShellError("模拟器拒绝了“\(arguments.joined(separator: " "))”：\(failure.dropFirst(3).trimmingCharacters(in: .whitespaces))")
        }
        return output
    }
}

extension DeviceControls {
    func refreshNetwork() async {
        guard let serial = serial() else { return }
        do {
            network = try await NetworkStatus.read(serial: serial)
        } catch {
            Log.error("\(deviceName): reading the network: \(error)")
        }
    }

    func setAirplaneMode(_ on: Bool) async {
        await changeNetwork(on ? "已打开飞行模式。" : "已关闭飞行模式。",
                            show: { $0.airplane = on }, settled: { $0.airplane == on }) {
            _ = try await Adb.shell("cmd connectivity airplane-mode \(on ? "enable" : "disable")", serial: $0)
        }
    }

    func setWifi(_ on: Bool) async {
        await changeNetwork(on ? "已打开 Wi‑Fi。" : "已关闭 Wi‑Fi。",
                            show: { $0.wifi = on }, settled: { $0.wifi == on }) {
            _ = try await Adb.shell("svc wifi \(on ? "enable" : "disable")", serial: $0)
        }
    }

    func setMobileData(_ on: Bool) async {
        await changeNetwork(on ? "已打开移动数据。" : "已关闭移动数据。",
                            show: { $0.mobileData = on }, settled: { $0.mobileData == on }) {
            _ = try await Adb.shell("svc data \(on ? "enable" : "disable")", serial: $0)
        }
    }

    /// `IEthernetManager.setEthernetEnabled`, transaction 13 from Android 14 on; the shell holds the
    /// NETWORK_SETTINGS permission it needs.
    func setEthernet(_ on: Bool) async {
        await changeNetwork(on ? "已打开以太网。" : "已关闭以太网，设备断网了。",
                            show: { $0.ethernet = on }, settled: { $0.ethernet == on }) {
            let reply = try await Adb.shell("service call ethernet 13 i32 \(on ? 1 : 0)", serial: $0)
            guard reply.contains("Result: Parcel(") && !reply.contains("Exception") else {
                throw ShellError("设备拒绝切换以太网：\(reply.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
    }

    func setNetworkSpeed(_ id: String) async {
        let name = NetworkStatus.speeds.first { $0.id == id }?.name ?? id
        await changeNetwork("网络速度已设为\(name)。", show: { $0.speed = id }, settled: nil) {
            try await NetworkStatus.console(["network", "speed", id], serial: $0)
        }
    }

    func setNetworkDelay(_ id: String) async {
        let name = NetworkStatus.delays.first { $0.id == id }?.name ?? id
        await changeNetwork("网络延迟已设为\(name)。", show: { $0.delay = id }, settled: nil) {
            try await NetworkStatus.console(["network", "delay", id], serial: $0)
        }
    }

    /// Shows the change at once (`show`), runs it with the device's serial, then reads the network back.
    /// A switch takes the guest a moment, up to seconds for Ethernet, so the reading is repeated until it
    /// agrees with `settled`; meanwhile the switch stays where it was put, and only goes back if the device
    /// never gets there.
    private func changeNetwork(_ success: String, show: (inout NetworkStatus) -> Void,
                               settled: ((NetworkStatus) -> Bool)?,
                               _ change: @escaping (String) async throws -> Void) async {
        guard let serial = serial() else {
            message = Message(text: "还连不上设备的 adb，稍后再试。", isError: true)
            return
        }
        let before = network
        show(&network)
        do {
            try await change(serial)
        } catch {
            network = before
            Log.error("\(deviceName): \(error)")
            message = Message(text: (error as? ShellError)?.description ?? "操作失败：\(error.localizedDescription)", isError: true)
            return
        }
        guard let settled else {
            message = Message(text: success, isError: false)
            await refreshNetwork()
            return
        }
        for _ in 0..<20 {
            if let read = try? await NetworkStatus.read(serial: serial), settled(read) {
                network = read
                message = Message(text: success, isError: false)
                return
            }
            try? await Task.pause(for: .milliseconds(500))
        }
        await refreshNetwork()
        message = Message(text: "设备没有完成切换。", isError: true)
    }
}
