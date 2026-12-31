import AppKit
import SwiftUI

// MARK: - Sidebar

/// A host's section: its own row, then its AVDs.
struct RemoteHostSection: View {
    let manager: DeviceManager
    let link: RemoteHostLink
    let filter: String

    var body: some View {
        Section(link.host.title) {
            RemoteHostRow(link: link).tag(link.tag)
            ForEach(link.avds.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }) { avd in
                RemoteEmulatorRow(manager: manager, link: link, avd: avd).tag(link.deviceId(avd.id))
            }
        }
    }
}

private struct RemoteHostRow: View {
    let link: RemoteHostLink

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack").font(.system(size: 15)).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(link.host.destination).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Circle().fill(link.dotColor).frame(width: 8, height: 8).accessibilityHidden(true)
        }
        .padding(.vertical, 3)
    }

    private var subtitle: String {
        switch link.state {
        case .connecting: "正在连接…"
        case .failed: "连接失败"
        case .online: link.problem == nil ? "已连接" : "需要设置"
        }
    }
}

private struct RemoteEmulatorRow: View {
    let manager: DeviceManager
    let link: RemoteHostLink
    let avd: RemoteAvd

    var body: some View {
        let state = link.state(of: avd.id)
        let device = manager.phones.device(link.deviceId(avd.id))
        if state == .running, let device {
            PhysicalRow(manager: manager, device: device, selected: manager.selection == device.id)
        } else {
            HStack(spacing: 10) {
                Image(systemName: avd.isLandscape ? "ipad.landscape" : "iphone").font(.system(size: 17)).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(avd.name).lineLimit(1)
                    Text(state.label ?? avd.apiLabel ?? "已停止").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if state != .stopped, state != .unknown {
                    Circle().fill(.orange).frame(width: 8, height: 8).accessibilityHidden(true)
                }
            }
            .foregroundStyle(state == .unknown ? .secondary : .primary)
            .padding(.vertical, 3)
        }
    }
}

private extension RemoteHostLink.EmulatorState {
    var label: String? {
        switch self {
        case .stopped: nil
        case .starting: "正在启动…"
        case .running: "正在连接…"
        case .stopping: "正在停止…"
        case .unknown: "主机未连接"
        }
    }
}

private extension RemoteHostLink {
    var dotColor: Color {
        switch state {
        case .connecting: .orange
        case .failed: .red
        case .online: problem == nil ? .green : .orange
        }
    }
}

/// The context menu of a remote emulator's row.
struct RemoteEmulatorActions: View {
    let manager: DeviceManager
    let link: RemoteHostLink
    let avd: RemoteAvd

    var body: some View {
        switch link.state(of: avd.id) {
        case .stopped: Button("启动") { manager.start(avd, on: link) }
        case .starting, .running: Button("停止") { link.stop(avd.id) }
        case .stopping, .unknown: Button("停止") {}.disabled(true)
        }
        if let device = manager.phones.device(link.deviceId(avd.id)), device.isOnline {
            Divider()
            PhysicalActions(manager: manager, device: device, includeMain: true)
        }
    }
}

struct RemoteHostActions: View {
    let manager: DeviceManager
    let link: RemoteHostLink

    var body: some View {
        Button("重新连接") { link.reconnect() }
        Button("编辑…") { manager.sheet = .remoteHost(link.host) }
        Divider()
        Button("移除…") { manager.confirmation = .removeHost(link.host) }
    }
}

// MARK: - Detail

/// A host's page: whether it can run emulators, and what to do if not.
struct RemoteHostDetail: View {
    let manager: DeviceManager
    let link: RemoteHostLink

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    Image(systemName: "server.rack").font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(link.host.title).font(.system(size: 24, weight: .bold)).textSelection(.enabled)
                        HStack(spacing: 7) {
                            Circle().fill(link.dotColor).frame(width: 8, height: 8)
                            Text(status).font(.callout)
                        }
                    }
                }
                if case let .failed(message, _) = link.state {
                    RemoteNotice(text: message, command: nil)
                } else if let problem = link.problem {
                    RemoteNotice(text: problem.text, command: problem.command)
                }
                HStack(spacing: 8) {
                    Button("重新连接") { link.reconnect() }.disabled(link.state == .connecting)
                    Button("编辑…") { manager.sheet = .remoteHost(link.host) }
                    Button("移除…") { manager.confirmation = .removeHost(link.host) }
                }
                .controlSize(.large)
                if link.state == .online {
                    InfoGroup(title: "主机", rows: [
                        ("SSH", link.host.sshArguments.joined(separator: " ")),
                        ("系统", [link.facts.distribution, link.facts.arch].filter { !$0.isEmpty }.joined(separator: " · ")),
                        ("Android SDK", link.facts.sdk ?? "没有找到"),
                        ("硬件虚拟化", ["ok": "可用", "denied": "没有权限", "missing": "没有开启"][link.facts.kvm.rawValue] ?? "—"),
                        ("桌面", link.facts.display.map { "已登录（\($0)）" } ?? "没有登录"),
                        ("模拟器", link.avds.isEmpty ? "还没有" : "\(link.avds.count) 个，\(link.running.count) 个在运行"),
                    ])
                    if link.avds.isEmpty, link.facts.sdk != nil {
                        Text("在主机上用 Android Studio 或 avdmanager 新建模拟器，几秒后会出现在这里。").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Text("画面通过网络传来，两边都接网线时最流畅。用 Wi-Fi 时如果一顿一顿的，很可能是 Mac 的隔空投送和接力在抢占 Wi-Fi，给 Mac 接上网线就能避开。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var status: String {
        switch link.state {
        case .connecting: "正在连接…"
        case let .failed(_, retrying): retrying ? "连接失败，会自动重试" : "连接失败"
        case .online: "已连接"
        }
    }
}

/// What stands in the way, with the command that helps, ready to copy.
private struct RemoteNotice: View {
    let text: String
    let command: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let command {
                HStack(spacing: 8) {
                    Text(command).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("拷贝") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            }
        }
    }
}

/// A remote emulator: as a physical device once adb has it, until then what it is waiting for.
struct RemoteEmulatorDetail: View {
    let manager: DeviceManager
    let link: RemoteHostLink
    let avd: RemoteAvd

    var body: some View {
        let state = link.state(of: avd.id)
        let device = manager.phones.device(link.deviceId(avd.id))
        if state == .running, let device, device.state == .online {
            PhysicalDetail(manager: manager, device: device, stop: { link.stop(avd.id) })
        } else if state == .running, device?.state == .unauthorized {
            RemoteAuthorization(link: link, avd: avd)
        } else {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    Image(systemName: avd.isLandscape ? "ipad.landscape" : "iphone")
                        .font(.system(size: 44, weight: .light)).foregroundStyle(.secondary).frame(width: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(avd.name).font(.system(size: 24, weight: .bold)).textSelection(.enabled)
                        HStack(spacing: 7) {
                            if state == .starting || state == .running || state == .stopping { ProgressView().controlSize(.small) }
                            Text(status(state)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                if let problem = link.problem, state == .stopped { RemoteNotice(text: problem.text, command: problem.command) }
                HStack(spacing: 8) {
                    if state == .stopped || state == .unknown {
                        Button { manager.start(avd, on: link) } label: { Label("启动", systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut("o")
                            .disabled(state == .unknown || link.problem != nil)
                    } else {
                        Button { link.stop(avd.id) } label: { Label("停止", systemImage: "stop.fill") }
                            .disabled(state == .stopping)
                    }
                }
                .controlSize(.large)
                InfoGroup(title: "模拟器", rows: [
                    ("主机", link.host.title),
                    ("系统", avd.apiLabel ?? "—"),
                    ("架构", avd.abi ?? "—"),
                    ("分辨率", avd.resolution ?? "—"),
                    ("内存", avd.memory ?? "—"),
                ])
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func status(_ state: RemoteHostLink.EmulatorState) -> String {
        switch state {
        case .stopped: "已停止 · 在 \(link.host.title) 上运行，不占用这台 Mac 的内存"
        case .starting: "正在 \(link.host.title) 上启动，大约需要 20 秒…"
        case .running: "已启动，正在连接 adb…"
        case .stopping: "正在停止…"
        case .unknown: "主机未连接"
        }
    }
}

/// "Allow USB debugging?" of an emulator nobody sees the screen of: the question is read through the host's own
/// adb, which the emulator trusts, and answered there once the user agrees.
private struct RemoteAuthorization: View {
    let link: RemoteHostLink
    let avd: RemoteAvd
    @State private var prompt: DebuggingPrompt?
    @State private var problem: String?
    @State private var allowing = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.iphone").font(.system(size: 48, weight: .light)).foregroundStyle(.orange)
            Text("允许这台 Mac 调试“\(avd.name)”？").font(.title2.bold()).multilineTextAlignment(.center)
            Text("模拟器只信任启动它的主机。允许后，这台 Mac 就能显示画面、安装应用和调试，以后启动也不用再确认。")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let prompt {
                VStack(spacing: 4) {
                    Text("请求的密钥指纹").font(.caption).foregroundStyle(.secondary)
                    Text(prompt.fingerprint).font(.callout.monospaced()).textSelection(.enabled)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                Button(allowing ? "正在允许…" : "允许") { allow(prompt) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(allowing)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在等待模拟器的提示…").foregroundStyle(.secondary)
                }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Button("停止模拟器") { link.stop(avd.id) }.buttonStyle(.link)
        }
        .frame(maxWidth: 480)
        .padding(32)
        .task(id: avd.id) {
            prompt = nil
            while !Task.isCancelled {
                if !allowing {
                    do {
                        let found = try await link.debuggingPrompt(avd.id)
                        if !allowing, !Task.isCancelled { prompt = found }
                        problem = nil
                    } catch {
                        if !Task.isCancelled { problem = error.localizedDescription }
                    }
                }
                try? await Task.pause(for: .seconds(2))
            }
        }
    }

    private func allow(_ prompt: DebuggingPrompt) {
        allowing = true
        Task {
            defer { allowing = false }
            do { try await link.allowDebugging(prompt, on: avd.id) } catch { problem = "没有完成：\(error.localizedDescription)" }
        }
    }
}

// MARK: - Adding a host

struct RemoteHostSheet: View {
    let manager: DeviceManager
    @State private var host: RemoteHost
    @State private var port: String
    private let isNew: Bool
    @Environment(\.dismiss) private var dismiss

    init(manager: DeviceManager, host: RemoteHost?) {
        self.manager = manager
        isNew = host == nil
        _host = State(initialValue: host ?? RemoteHost())
        _port = State(initialValue: host?.port.map(String.init) ?? "")
    }

    private var destination: String { host.destination.trimmingCharacters(in: .whitespaces) }
    private var problem: String? {
        if let problem = RemoteHost.problem(withDestination: destination) { return problem }
        if !port.isEmpty, Int(port).map({ (1...65535).contains($0) }) != true { return "端口是 1 到 65535 之间的数字。" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "添加远程主机" : "编辑远程主机").font(.headline)
            Text("让模拟器在另一台 Linux 电脑上运行，画面和 adb 通过 SSH 接到这台 Mac。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("SSH 地址", text: $host.destination, prompt: Text("user@192.168.1.20，或 ~/.ssh/config 里的名称"))
                TextField("端口", text: $port, prompt: Text("默认"))
                TextField("名称", text: $host.name, prompt: Text("可选"))
                TextField("SDK 路径", text: Binding(get: { host.sdkPath ?? "" }, set: { host.sdkPath = $0.isEmpty ? nil : $0 }),
                          prompt: Text("可选，默认自动查找"))
            }
            .textFieldStyle(.roundedBorder)
            Text("需要能用密钥登录。还没有设置过的话，先在终端运行 ssh-copy-id \(destination.isEmpty ? "user@主机" : destination)。")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let problem, !destination.isEmpty { Text(problem).font(.callout).foregroundStyle(.red) }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "添加" : "保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func save() {
        host.destination = destination
        host.name = host.name.trimmingCharacters(in: .whitespaces)
        host.port = Int(port)
        host.sdkPath = host.sdkPath?.trimmingCharacters(in: .whitespaces)
        manager.remotes.save(host)
        manager.selection = manager.remotes.links.first { $0.host.id == host.id }?.tag
        dismiss()
    }
}
