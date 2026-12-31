import Foundation

// What is said about a phone, on both systems.
extension PhysicalDevice {
    private var details: DeviceInfo { info ?? DeviceInfo() }

    /// How it is connected, for the list.
    var brief: String {
        switch state {
        case .online:
            return info.map { "\(link) · Android \($0.androidVersion)" } ?? link
        case .unauthorized: return remoteHost == nil ? "等待在手机上允许 USB 调试" : "等待允许调试"
        case .connecting: return "正在连接…"
        case .offline: return isWireless ? "离线 · Wi-Fi" : "离线"
        case .noPermissions: return "没有 USB 访问权限"
        }
    }

    var headline: String {
        let info = details
        let model = [info.manufacturer.capitalized, info.model].filter { !$0.isEmpty }.joined(separator: " ")
        return "\(model) · Android \(info.androidVersion) · API \(info.sdk)"
    }

    var deviceRows: [(String, String)] {
        let info = details
        var resolution = "\(info.width) × \(info.height)"
        if let density = info.density { resolution += " · \(density) dpi" }
        return [
            ("型号", info.codename.isEmpty ? info.model : "\(info.model)（\(info.codename)）"),
            ("分辨率", resolution),
            ("方向", info.isLandscapeNatural ? "横屏为主（跟随设备）" : "竖屏为主（跟随设备）"),
        ]
    }

    var systemRows: [(String, String)] {
        let info = details
        return [
            ("Android 版本", "\(info.androidVersion)（API \(info.sdk)）"),
            ("安全补丁", info.securityPatch ?? "—"),
            ("版本号", info.buildId ?? "—"),
            ("架构", info.abi ?? "—"),
        ]
    }

    var hardwareRows: [(String, String)] {
        let info = details
        let bytes = { (value: Int64?) in value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } }
        var battery = info.batteryLevel.map { "\($0)%" } ?? "—"
        if info.charging { battery += " · 正在充电" }
        let storage = bytes(info.storageFree).flatMap { free in bytes(info.storageTotal).map { "可用 \(free) / 共 \($0)" } } ?? "—"
        return [
            ("电池", battery),
            ("存储", storage),
            ("内存", bytes(info.memory) ?? "—"),
        ]
    }

    var connectionRows: [(String, String)] {
        let info = details
        var rows = [("方式", remoteHost.map { "通过“\($0)”" } ?? (isWireless ? "Wi-Fi（无线调试）" : "USB"))]
        if let serial = serial { rows.append((isWireless ? "地址" : "序列号", serial)) }
        if serials.count > 1 { rows.append(("也连着", serials.filter { $0 != serial }.joined(separator: ", "))) }
        let mirroring = info.sdk < 21 ? "不支持（需要 Android 5.0）"
            : info.sdk >= 30 ? "支持 · 声音可转到电脑" : "支持 · 声音需要 Android 11"
        rows.append(("投屏", mirroring))
        return rows
    }

    var offlineReason: String {
        wasDisconnected ? "你断开了这台设备，它不会自动连回来，本 App 运行时其他程序也不能通过无线调试连着它。要再用它，点“重新连接”。"
            : isWireless ? "设备休眠、换了网络或关了“无线调试”都会断开。配对过的设备会一直列在这里，回到同一网络后通常会自动连上。"
            : "adb 报告这台设备离线。拔下数据线再插上，或者点“重新连接”。"
    }

    /// What forgetting it does and, for a device paired with Wireless debugging, what only the device can do.
    var forgetWarning: String {
        let paired = service != nil || serials.contains(where: AdbDevice.isService)
        return (wirelessSerials.isEmpty ? "它会从列表中移除" : "它的 Wi-Fi 连接会断开，并从列表中移除")
            + (paired
               ? "，以后不再自动连接。要再通过 Wi-Fi 使用它，需要在这里重新配对；在那之前，本 App 运行时 Android Studio 等程序也不能通过无线调试连着它。\n\n设备上的配对记录只能在设备上删除。要一并清除，请在设备的“开发者选项 › 无线调试 › 已配对的设备”里移除\(HostPlatform.computer)。"
               : "。以后可以用数据线再切换为无线连接。")
    }
}
