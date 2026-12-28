import AppKit
import SwiftUI

/// The detail pane while there is no SDK: install Java first if it is missing, then download the SDK (or pick
/// one already on disk), with the download's progress and failure.
struct SdkOnboardingView: View {
    @Bindable var manager: DeviceManager
    @State private var showsLicense = false

    private var installer: SdkInstaller { manager.installer }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    switch installer.phase {
                    case .installing: downloading
                    case .failed: failed
                    case .idle, .done:
                        if case .found = manager.java { missing } else { javaMissing }
                    }
                }
                .frame(width: 460)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .onAppear { installer.loadManifest() }
        .sheet(isPresented: $showsLicense) { LicenseSheet(installer: installer) }
    }

    // MARK: Pages

    /// F: Java is needed before the SDK can be downloaded.
    @ViewBuilder private var javaMissing: some View {
        let tooOld: String? = if case let .tooOld(_, version) = manager.java { version } else { nil }
        heading(symbol: "cup.and.saucer",
                title: tooOld == nil ? "需要先安装 Java" : "Java 版本太旧",
                text: tooOld.map { "没有检测到 Android SDK。下载 SDK 要用 Java \(Java.minimumVersion) 或更高版本，\n这台 Mac 上只找到 Java \($0)。" }
                    ?? "没有检测到 Android SDK。下载 SDK 要用 Java \(Java.minimumVersion) 或更高版本，\n这台 Mac 上没有找到。")
        if let error = manager.javaFolderError { ErrorBanner(text: error).padding(.top, 16) }
        VStack(alignment: .leading, spacing: 14) {
            Step(number: 1) {
                Text("安装 Java \(Java.minimumVersion) 或更高版本，任选一种：")
                HStack(spacing: 8) {
                    Text("终端运行").foregroundStyle(.secondary)
                    Text(Self.brewCommand)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.brewCommand, forType: .string)
                    }
                    .controlSize(.small)
                }
                HStack(spacing: 4) {
                    Text("或者从").foregroundStyle(.secondary)
                    Link("adoptium.net", destination: URL(string: "https://adoptium.net/temurin/releases/?os=mac&version=\(Java.minimumVersion)")!)
                    Text("下载 Temurin \(Java.minimumVersion) 安装包").foregroundStyle(.secondary)
                }
            }
            Step(number: 2) {
                HStack(spacing: 2) {
                    Text("Java 装在其他位置：")
                    Button("选择 Java 位置…") { manager.chooseJava() }.buttonStyle(.link)
                }
                Text("从访达打开的 App 读不到终端里设置的 JAVA_HOME，需要在这里指定。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Step(number: 3) {
                Text("回到这里，Emulator Shell 会自动检测到它。")
            }
        }
        .card()
        .padding(.top, 20)
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {} label: { Label("下载并安装 Android SDK", systemImage: "arrow.down.to.line") }
                    .buttonStyle(.borderedProminent)
                    .disabled(true)
                Button("重新检测") { manager.refreshEnvironment() }
            }
            .controlSize(.large)
            Text("检测到 Java 后才能下载 SDK").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 20)
        HStack(spacing: 2) {
            Text("已经有 SDK？").foregroundStyle(.secondary)
            Button("选择 SDK 文件夹…") { manager.chooseSdkFolder() }.buttonStyle(.link)
        }
        .font(.callout)
        .padding(.top, 16)
        if let error = manager.sdkFolderError { ErrorBanner(text: error).padding(.top, 12) }
    }

    /// A (and D, with the refused folder): what will be downloaded, and the button to do it.
    @ViewBuilder private var missing: some View {
        heading(symbol: "folder.badge.questionmark", title: "没有检测到 Android SDK",
                text: "Emulator Shell 要用 Android SDK 里的模拟器和 adb 运行设备，\n在 \(Sdk.displayPath(Sdk.defaultRoot)) 没有找到它。")
        if let error = manager.sdkFolderError { ErrorBanner(text: error).padding(.top, 16) }
        componentList.padding(.top, manager.sdkFolderError == nil ? 22 : 14)
        location(trailing: installer.remainingBytes.map { "共 \(Self.size($0))" })
        if let error = installer.manifestError {
            Text("读不到下载列表：\(error)").font(.caption).foregroundStyle(.red).padding(.top, 8)
        }
        VStack(spacing: 8) {
            Button { installer.install() } label: { Label("下载并安装", systemImage: "arrow.down.to.line") }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            HStack(spacing: 2) {
                Text("点击即表示同意").foregroundStyle(.secondary)
                Button("Android SDK 许可协议") { showsLicense = true }.buttonStyle(.link)
            }
            .font(.caption)
        }
        .padding(.top, 20)
        footer
    }

    /// B: the download in progress.
    @ViewBuilder private var downloading: some View {
        heading(symbol: "arrow.down.circle", title: "正在下载 Android SDK",
                text: "装好后会自动打开设备列表。下载期间可以继续用别的 App，\n但请不要退出 Emulator Shell。", tint: .accentColor)
        VStack(spacing: 6) {
            let step = installer.step
            HStack {
                Text("第 \(step.current) 步，共 \(step.total) 步")
                Spacer()
                Text(installer.overallProgress, format: .percent.precision(.fractionLength(0)))
            }
            .font(.caption)
            ProgressView(value: installer.overallProgress).accessibilityLabel("总进度")
        }
        .padding(.top, 22)
        componentList.padding(.top, 14)
        location(trailing: nil)
        Button("取消") { installer.cancel() }
            .controlSize(.large)
            .padding(.top, 20)
    }

    /// C: a part failed; what is in place stays, and a retry downloads the rest.
    @ViewBuilder private var failed: some View {
        heading(symbol: "folder.badge.questionmark", title: "Android SDK 没有装完", text: "已经装好的组件会保留，重试时只下载剩下的。")
        componentList.padding(.top, 22)
        location(trailing: installer.remainingBytes.map { "还需 \(Self.size($0))" })
        Button("重试") { installer.install() }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 20)
        footer
    }

    // MARK: Parts

    private func heading(symbol: String, title: String, text: String, tint: Color = .secondary) -> some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 50, weight: .light))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title).font(.title2.bold()).padding(.top, 16)
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    private var componentList: some View {
        VStack(spacing: 0) {
            ForEach(Array(installer.components.enumerated()), id: \.element.id) { index, component in
                if index > 0 { Divider() }
                ComponentRow(component: component)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.6)))
    }

    private func location(trailing: String?) -> some View {
        HStack {
            Text("安装到 \(Sdk.displayPath(installer.target))")
            Spacer()
            if let trailing { Text(trailing) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.top, 10)
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 2) {
            Text("已经有 SDK？").foregroundStyle(.secondary)
            Button("选择 SDK 文件夹…") { manager.chooseSdkFolder() }.buttonStyle(.link)
            Text("·").foregroundStyle(.secondary)
            Button("重新检测") { manager.refreshEnvironment() }.buttonStyle(.link)
        }
        .font(.callout)
        .padding(.top, 18)
    }

    static let brewCommand = "brew install openjdk@\(Java.minimumVersion)"

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct ComponentRow: View {
    let component: SdkInstaller.Component

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(component.title)
                Text(detail).font(.caption).foregroundStyle(failed ? .red : .secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private var failed: Bool { if case .failed = component.status { true } else { false } }

    @ViewBuilder private var icon: some View {
        switch component.status {
        case .installed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 17))
        case let .failed(message):
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).font(.system(size: 17)).help(message)
        case let .downloading(received, _):
            let fraction = component.archive.map { Double(received) / Double(max($0.size, 1)) } ?? 0
            ProgressView(value: min(fraction, 1)).progressViewStyle(.circular).controlSize(.small)
        case .installing:
            ProgressView().controlSize(.small)
        case .pending:
            Image(systemName: "shippingbox").foregroundStyle(.secondary).font(.system(size: 15))
        }
    }

    private var detail: String {
        let size = component.archive.map { SdkOnboardingView.size($0.size) }
        switch component.status {
        case .installed: return "已安装"
        case let .failed(message): return "下载失败：\(message)"
        case .installing: return "正在解压…"
        case let .downloading(received, speed):
            var parts = ["正在下载", "\(SdkOnboardingView.size(received)) / \(size ?? "…")"]
            if let speed, speed > 0, let total = component.archive?.size {
                let seconds = Double(total - received) / speed
                let formatter = DateComponentsFormatter()
                formatter.unitsStyle = .short
                formatter.allowedUnits = seconds >= 60 ? [.hour, .minute] : [.second]
                formatter.maximumUnitCount = 2
                if let text = formatter.string(from: max(seconds, 1)) { parts.append("剩余约 \(text)") }
            }
            return parts.joined(separator: " · ")
        case .pending:
            return [component.detail, size].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

private struct Step<Content: View>: View {
    let number: Int
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.caption.bold())
                .frame(width: 20, height: 20)
                .background(Circle().fill(.quaternary))
            VStack(alignment: .leading, spacing: 8) { content }
            Spacer(minLength: 0)
        }
    }
}

struct ErrorBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.red).accessibilityHidden(true)
            Text(text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(0.25)))
    }
}

private extension View {
    func card() -> some View {
        padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.6)))
    }
}

/// The license the download button agrees to, as the repository gives it.
private struct LicenseSheet: View {
    let installer: SdkInstaller
    @Environment(\.dismiss) private var dismiss

    private var text: String? {
        let id = installer.components.compactMap(\.archive?.license).first ?? "android-sdk-license"
        return installer.licenses[id]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Android SDK 许可协议").font(.headline)
            if let text {
                ScrollView {
                    Text(text).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            } else if let error = installer.manifestError {
                Text("读不到许可协议：\(error)").foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("好") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 620, height: 520)
        .onAppear { installer.loadManifest() }
    }
}

// MARK: - Android SDK sheet

/// Every SDK on this Mac, to switch between them or add one: some people keep several (backups, an external
/// disk). The list is read when the sheet opens and on 重新查找.
struct SdkSheet: View {
    let manager: DeviceManager
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [SdkFolder] = []
    @State private var selection: String?
    @State private var error: String?

    private var current: String { Sdk.root.standardizedFileURL.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Android SDK").font(.headline)
            Text("启动模拟器、运行 adb、新建设备都用选中的这份 SDK。")
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            VStack(spacing: 0) {
                ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
                    if index > 0 { Divider() }
                    row(folder)
                }
                if folders.isEmpty {
                    Text("这台 Mac 上没有找到 SDK").foregroundStyle(.secondary).padding(16)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.top, 16)
            if let error { ErrorBanner(text: error).padding(.top, 10) }
            HStack(spacing: 16) {
                Button("添加文件夹…") { add() }
                Button("在访达中显示") {
                    if let selection { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: selection)]) }
                }
                .disabled(selection.map { !FileManager.default.fileExists(atPath: $0) } ?? true)
                Button("重新查找") { scan() }
            }
            .buttonStyle(.link)
            .font(.callout)
            .padding(.top, 10)
            Label("切换后，正在运行的设备不受影响，下次启动时用新的 SDK。模拟器列表来自 \(Sdk.displayPath(Sdk.avdHome))，各份 SDK 共用；用到的系统镜像不在新 SDK 里的设备会标出来。",
                  systemImage: "info.circle")
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.6)))
                .padding(.top, 16)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("使用这份 SDK") {
                    if let selection { manager.useSdk(URL(fileURLWithPath: selection)) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil || selection == current && Sdk.isInstalled)
            }
            .padding(.top, 20)
        }
        .padding(24)
        .frame(width: 620)
        .onAppear(perform: scan)
    }

    private func row(_ folder: SdkFolder) -> some View {
        let selected = selection == folder.id
        return Button {
            if folder.isSdk { selection = folder.id }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(Sdk.displayPath(folder.url)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        if folder.id == current && Sdk.isInstalled { Tag(text: "正在使用", highlighted: true) }
                        ForEach(folder.tags, id: \.self) { Tag(text: $0, highlighted: false) }
                    }
                    summary(folder).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.08) : .clear)
        }
        .buttonStyle(.plain)
        .opacity(folder.isSdk ? 1 : 0.5)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func summary(_ folder: SdkFolder) -> Text {
        var parts: [String] = []
        if let version = folder.emulator { parts.append("模拟器 \(version)") }
        if let version = folder.platformTools { parts.append("平台工具 \(version)") }
        if let version = folder.cmdlineTools { parts.append("命令行工具 \(version)") }
        if folder.isSdk { parts.append("\(folder.imageCount) 个系统镜像") }
        let text = Text(parts.joined(separator: " · "))
        guard let missing = folder.missing else { return text }
        return parts.isEmpty ? Text(missing).foregroundColor(.orange) : text + Text(" · ") + Text(missing).foregroundColor(.orange)
    }

    private func scan() {
        folders = SdkFolder.scan()
        if selection == nil || !folders.contains(where: { $0.id == selection && $0.isSdk }) {
            selection = folders.first { $0.id == current && $0.isSdk }?.id ?? folders.first(where: \.isSdk)?.id
        }
    }

    private func add() {
        guard let picked = DeviceManager.pickFolder(message: "选择 Android SDK 所在的文件夹（含有 emulator、platform-tools 的那个）",
                                                    startingAt: FileManager.default.homeDirectoryForCurrentUser)
        else { return }
        guard let folder = [picked, picked.appendingPathComponent("sdk")].first(where: Sdk.isSdk) else {
            error = "「\(picked.lastPathComponent)」不是 Android SDK 文件夹：里面没有 emulator、platform-tools 或 cmdline-tools。"
            return
        }
        error = nil
        SdkFolder.remember(folder)
        scan()
        selection = folder.standardizedFileURL.path
    }
}

private struct Tag: View {
    let text: String
    let highlighted: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(highlighted ? Color.accentColor : .secondary)
            .background(RoundedRectangle(cornerRadius: 4).fill(highlighted ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12)))
    }
}
