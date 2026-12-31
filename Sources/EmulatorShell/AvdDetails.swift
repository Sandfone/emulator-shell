import Foundation

/// What the detail page tells of an AVD, on every platform.
extension DeviceManager {
    func modelName(of avd: Avd) -> String {
        let type = deviceType(of: avd)?.name ?? avd.deviceTypeId ?? "未知设备"
        return [avd.manufacturer, type].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func headline(of avd: Avd) -> String {
        guard let image = self.image(of: avd) else { return modelName(of: avd) }
        return "\(modelName(of: avd)) · \(image.apiLabel) · \(image.kindLabel)"
    }

    func deviceRows(of avd: Avd) -> [(String, String)] {
        [
            ("型号", modelName(of: avd)),
            ("分辨率", avd.resolution ?? "—"),
            ("初始方向", avd.isLandscape ? "横屏" : "竖屏"),
        ]
    }

    func systemRows(of avd: Avd) -> [(String, String)] {
        guard let image = self.image(of: avd) else {
            return [("系统镜像", "缺失：\(avd.sysdir ?? "未设置")")]
        }
        return [
            ("系统镜像", image.apiLabel + (image.extensionLevel.map { "（扩展级别 \($0)）" } ?? "")),
            ("版本类型", image.kindLabel),
            ("架构", avd.config["abi.type"] ?? image.abi),
        ]
    }

    func hardwareRows(of avd: Avd) -> [(String, String)] {
        let ram = avd.config["hw.ramSize"].flatMap { Double($0.replacingOccurrences(of: "M", with: "")) }
        let gpu = avd.config["hw.gpu.mode"] ?? "auto"
        let cameras = ["virtualscene": "虚拟场景", "emulated": "模拟", "webcam0": HostPlatform.camera, "none": "无"]
        return [
            ("内存", ram.map { String(format: "%g GB", $0 / 1024) } ?? "—"),
            ("内部存储 / SD 卡", "\(formatConfigSize(avd.config["disk.dataPartition.size"]) ?? "—") / \(formatConfigSize(avd.config["sdcard.size"]) ?? "无")"),
            ("图形", ["host", "auto"].contains(gpu) ? "主机 GPU" : "软件渲染"),
            ("摄像头", "后置 \(cameras[avd.config["hw.camera.back"] ?? "none"] ?? "无") · 前置 \(cameras[avd.config["hw.camera.front"] ?? "none"] ?? "无")"),
        ]
    }

    func storageRows(of avd: Avd) -> [(String, String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            ("启动方式", avd.isColdBoot ? "每次冷启动" : "快速启动"),
            ("占用空间", sizes[avd.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "计算中…"),
            ("位置", avd.folder.path.replacingOccurrences(of: home, with: "~")),
        ]
    }

    /// Whether the next start is a quick one.
    func hasSnapshot(_ avd: Avd) -> Bool {
        FileManager.default.fileExists(atPath: avd.folder.appendingPathComponent("snapshots/default_boot").path)
    }
}
