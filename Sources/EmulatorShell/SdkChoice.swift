import Foundation

// Which SDK and which Java are used, on both systems.
extension DeviceManager {
    /// The onboarding pages replace the detail pane while there is no SDK, and stay through a download
    /// (the first part to arrive already makes the folder an SDK) and its failure.
    var showsOnboarding: Bool { !sdkInstalled || installer.phase == .installing || installer.phase == .failed }

    /// Looks for the SDK and Java again: when the app comes to the front, the user may have installed or moved
    /// either meanwhile.
    func refreshEnvironment() {
        guard !installer.isInstalling else { return }
        Sdk.refresh()
        if Sdk.root != sdkRoot || Sdk.isInstalled != sdkInstalled {
            sdkChanged()
        } else {
            if !sdkInstalled, java != Java.status { java = Java.status }
            installer.refreshStatuses()
            reload()
        }
    }

    /// Everything read from the SDK is read again from the one now in use.
    func sdkChanged() {
        Sdk.refresh()
        sdkRoot = Sdk.root
        sdkInstalled = Sdk.isInstalled
        java = sdkInstalled ? java : Java.status
        sdkFolderError = nil
        installer.refreshStatuses()
        deviceTypes = []
        reload()
        phones.sdkChanged()
        Task { await loadDeviceTypes() }
    }

    /// Uses `folder` from now on, also when launched with `ANDROID_HOME` set.
    func useSdk(_ folder: URL) {
        UserDefaults.keep(folder.standardizedFileURL.path, forKey: Sdk.chosenKey)
        SdkFolder.remember(folder)
        sdkChanged()
    }

    /// A folder that holds no SDK is refused on the onboarding page.
    func takeSdkFolder(_ picked: URL) {
        if let folder = SdkFolder.sdk(in: picked) { useSdk(folder) } else { sdkFolderError = SdkFolder.refusal(picked) }
    }

    /// A JDK's folder, version 17 or later.
    func takeJava(_ picked: URL) {
        guard let home = Java.normalizedHome(picked), let version = Java.version(ofHome: home) else {
            javaFolderError = "「\(picked.lastPathComponent)」里没有 Java（找不到 bin/java）。"
            return
        }
        guard version.major >= Java.minimumVersion else {
            javaFolderError = "「\(picked.lastPathComponent)」是 Java \(version.text)，需要 \(Java.minimumVersion) 或更高版本。"
            return
        }
        javaFolderError = nil
        UserDefaults.keep(home.path, forKey: Java.chosenKey)
        Java.refresh()
        java = Java.status
    }
}

extension SdkFolder {
    /// The SDK the user means: the folder itself or, for its parent (`~/Library/Android`, `~/Android`), the one inside.
    static func sdk(in picked: URL) -> URL? { [picked, picked.appendingPathComponent(Sdk.defaultRoot.lastPathComponent)].first(where: Sdk.isSdk) }
    static func refusal(_ picked: URL) -> String { "「\(picked.lastPathComponent)」不是 Android SDK 文件夹：里面没有 emulator、platform-tools 或 cmdline-tools。" }

    /// What it holds, in short.
    var summary: String {
        var parts: [String] = []
        if let emulator { parts.append("模拟器 \(emulator)") }
        if let platformTools { parts.append("平台工具 \(platformTools)") }
        if let cmdlineTools { parts.append("命令行工具 \(cmdlineTools)") }
        if isSdk { parts.append("\(imageCount) 个系统镜像") }
        return parts.joined(separator: " · ")
    }
}

extension SdkInstaller {
    nonisolated static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// The license the download button agrees to, as the repository gives it.
    var licenseText: String? { licenses[components.compactMap(\.archive?.license).first ?? "android-sdk-license"] }
}

extension SdkInstaller.Component {
    /// How far it is, in a line.
    var progressText: String {
        let size = archive.map { SdkInstaller.size($0.size) }
        switch status {
        case .installed: return "已安装"
        case let .failed(message): return "下载失败：\(message)"
        case .installing: return "正在解压…"
        case let .downloading(received, speed):
            var parts = ["正在下载", "\(SdkInstaller.size(received)) / \(size ?? "…")"]
            if let speed, speed > 0, let total = archive?.size {
                let seconds = max(1, Int(Double(total - received) / speed))
                parts.append("剩余约 " + (seconds >= 3600 ? "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分钟" : seconds >= 60 ? "\(seconds / 60) 分钟" : "\(seconds) 秒"))
            }
            return parts.joined(separator: " · ")
        case .pending: return [detail, size].compactMap { $0 }.joined(separator: " · ")
        }
    }
}
