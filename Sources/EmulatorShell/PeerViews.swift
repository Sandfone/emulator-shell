import AppKit
import SwiftUI

// MARK: - Labels

extension PeerPlatform {
    var symbol: String {
        switch self {
        case .macos: "desktopcomputer"
        case .windows: "pc"
        default: "server.rack"
        }
    }
}

private extension PeerLink {
    var dotColor: Color {
        switch state {
        case .connecting: .orange
        case .failed: .secondary
        case .online: remote.problem.isEmpty ? .green : .orange
        }
    }

    /// What an emulator is doing, for its row; nil when it is stopped.
    func activity(_ avd: PeerAvd) -> String? {
        guard state == .online else { return "电脑未连接" }
        if busy.contains(avd.id) { return "正在处理…" }
        switch avd.state {
        case .booting: return "正在启动…"
        case .running: return avd.failure.isEmpty ? "正在连接…" : "无法使用"
        case .stopping: return "正在停止…"
        default: return avd.failure.isEmpty ? nil : "启动失败"
        }
    }
}

// MARK: - Sidebar

/// A paired computer and its emulators.
struct PeerSection: View {
    let manager: DeviceManager
    let link: PeerLink
    let filter: String

    var body: some View {
        let avds = link.avds.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
        Section(link.known.name) {
            HStack(spacing: 10) {
                Image(systemName: link.platform.symbol).font(.system(size: 15)).frame(width: 22)
                Text(status).lineLimit(1)
                Spacer(minLength: 4)
                Circle().fill(link.dotColor).frame(width: 8, height: 8).accessibilityHidden(true)
            }
            .padding(.vertical, 3)
            .tag(link.tag)
            ForEach(avds, id: \.id) { avd in PeerRow(manager: manager, link: link, avd: avd).tag(link.deviceId(avd.id)) }
        }
    }

    private var status: String {
        switch link.state {
        case .connecting: "正在连接…"
        case .failed: "未连接"
        case .online: link.remote.problem.isEmpty ? "已连接" : "需要处理"
        }
    }
}

private struct PeerRow: View {
    let manager: DeviceManager
    let link: PeerLink
    let avd: PeerAvd

    var body: some View {
        if let device = manager.phones.device(link.deviceId(avd.id)), device.isOnline, avd.state == .running {
            PhysicalRow(manager: manager, device: device, selected: manager.selection == device.id)
        } else {
            HStack(spacing: 10) {
                Image(systemName: avd.deviceCategory.symbol).font(.system(size: 17)).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(avd.name).lineLimit(1)
                    Text(link.activity(avd) ?? (avd.api.isEmpty ? "已停止" : avd.api)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if link.state == .online, avd.state != .stopped {
                    Circle().fill(.orange).frame(width: 8, height: 8).accessibilityHidden(true)
                }
            }
            .foregroundStyle(link.state == .online ? .primary : .secondary)
            .padding(.vertical, 3)
        }
    }
}

struct PeerEmulatorActions: View {
    let manager: DeviceManager
    let link: PeerLink
    let avd: PeerAvd

    var body: some View {
        let stopped = avd.state == .stopped && link.state == .online && !link.busy.contains(avd.id)
        if avd.state == .stopped {
            Button("启动") { manager.start(avd, on: link) }.disabled(!stopped)
            Button("冷启动") { manager.start(avd, on: link, coldBoot: true) }.disabled(!stopped)
        } else {
            Button("停止") { link.stop(avd) }.disabled(link.state != .online || avd.state == .stopping)
        }
        if let device = manager.phones.device(link.deviceId(avd.id)), device.isOnline {
            Divider()
            PhysicalActions(manager: manager, device: device, includeMain: true)
        }
        Divider()
        Button("编辑…") { manager.editPeerAvd(avd, on: link) }.disabled(!stopped)
        Button("擦除数据…") { manager.confirmation = .wipePeerAvd(link, avd) }.disabled(!stopped)
        Button("删除…") { manager.confirmation = .deletePeerAvd(link, avd) }.disabled(!stopped)
    }
}

struct PeerActions: View {
    let manager: DeviceManager
    let link: PeerLink

    var body: some View {
        Button("新建模拟器…") { manager.newPeerAvd(on: link) }.disabled(link.state != .online)
        Button("系统镜像…") { manager.sheet = .peerImages(link) }.disabled(link.state != .online)
        Divider()
        Button("重新连接") { link.reconnect() }
        Button("取消配对…") { manager.confirmation = .forgetPeer(link) }
    }
}

// MARK: - Detail

struct PeerDetail: View {
    let manager: DeviceManager
    let link: PeerLink

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    Image(systemName: link.platform.symbol).font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(link.known.name).font(.system(size: 24, weight: .bold)).textSelection(.enabled)
                        HStack(spacing: 7) {
                            Circle().fill(link.dotColor).frame(width: 8, height: 8)
                            Text(status).font(.callout)
                        }
                    }
                }
                if case let .failed(message) = link.state { PeerNotice(text: message) }
                if link.state == .online, !link.remote.problem.isEmpty { PeerNotice(text: link.remote.problem) }
                HStack(spacing: 8) {
                    if link.state == .online {
                        Button { manager.newPeerAvd(on: link) } label: { Label("新建模拟器", systemImage: "plus") }
                            .buttonStyle(.borderedProminent)
                            .disabled(!link.remote.problem.isEmpty)
                        Button("系统镜像…") { manager.sheet = .peerImages(link) }.disabled(!link.remote.problem.isEmpty)
                    } else {
                        Button("重新连接") { link.reconnect() }.disabled(link.state == .connecting)
                    }
                    Button("取消配对…") { manager.confirmation = .forgetPeer(link) }
                }
                .controlSize(.large)
                if link.state == .online {
                    InfoGroup(title: "电脑", rows: [
                        ("系统", link.platform.title),
                        ("地址", link.known.addresses.first ?? "—"),
                        ("处理器", "\(link.remote.cpuCount) 核"),
                        ("内存", bytes(link.remote.memoryBytes, .memory)),
                        ("可用空间", bytes(link.remote.freeDiskBytes, .file)),
                        ("模拟器", link.avds.isEmpty ? "还没有" : "\(link.avds.count) 个，\(link.avds.filter { $0.state != .stopped }.count) 个在运行"),
                    ])
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func bytes(_ count: UInt64, _ style: ByteCountFormatter.CountStyle) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: style)
    }

    private var status: String {
        switch link.state {
        case .connecting: "正在连接…"
        case .failed: "未连接，会自动重试"
        case .online: "已连接"
        }
    }
}

private struct PeerNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// An emulator on a paired computer: as a device once adb has it, until then what it is waiting for.
struct PeerEmulatorDetail: View {
    let manager: DeviceManager
    let link: PeerLink
    let avd: PeerAvd

    var body: some View {
        if link.state == .online, avd.state == .running, let device = manager.phones.device(link.deviceId(avd.id)), device.state == .online {
            PhysicalDetail(manager: manager, device: device, stop: { link.stop(avd) })
        } else {
            ScrollView { waiting }
        }
    }

    private var idle: Bool { link.state == .online && avd.state == .stopped && !link.busy.contains(avd.id) }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                Image(systemName: avd.deviceCategory.symbol).font(.system(size: 44, weight: .light)).foregroundStyle(.secondary).frame(width: 60)
                VStack(alignment: .leading, spacing: 4) {
                    Text(avd.name).font(.system(size: 24, weight: .bold)).textSelection(.enabled)
                    HStack(spacing: 7) {
                        if !idle, link.state == .online, avd.state != .running || avd.failure.isEmpty { ProgressView().controlSize(.small) }
                        Text(status).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if case let .failed(message) = link.state { PeerNotice(text: message) }
            if idle || avd.state == .running, !avd.failure.isEmpty { PeerNotice(text: avd.failure) }
            HStack(spacing: 8) {
                if avd.state == .stopped || link.state != .online {
                    Button { manager.start(avd, on: link) } label: { Label("启动", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("o")
                        .disabled(!idle || !link.remote.problem.isEmpty)
                    Button("编辑…") { manager.editPeerAvd(avd, on: link) }.disabled(!idle)
                    Menu("更多") {
                        Button("冷启动") { manager.start(avd, on: link, coldBoot: true) }
                        Divider()
                        Button("擦除数据…") { manager.confirmation = .wipePeerAvd(link, avd) }
                        Button("删除…") { manager.confirmation = .deletePeerAvd(link, avd) }
                    }
                    .fixedSize()
                    .disabled(!idle)
                } else {
                    Button { link.stop(avd) } label: { Label("停止", systemImage: "stop.fill") }.disabled(avd.state == .stopping)
                }
            }
            .controlSize(.large)
            InfoGroup(title: "模拟器", rows: [
                ("电脑", link.known.name),
                ("系统", avd.api.isEmpty ? "系统镜像缺失" : avd.api),
                ("架构", avd.abi.isEmpty ? "—" : avd.abi),
                ("分辨率", avd.width == 0 ? "—" : "\(avd.width) × \(avd.height)"),
                ("内存", "\(avd.form.ramMb) MB"),
                ("占用空间", avd.sizeBytes == 0 ? "—" : ByteCountFormatter.string(fromByteCount: Int64(clamping: avd.sizeBytes), countStyle: .file)),
            ])
        }
        .frame(maxWidth: 520, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var status: String {
        guard link.state == .online else { return "“\(link.known.name)”没有连接" }
        if link.busy.contains(avd.id) { return "正在处理…" }
        switch avd.state {
        case .booting: return "正在“\(link.known.name)”上启动…"
        case .running:
            if !avd.failure.isEmpty { return "已启动，但是无法使用" }
            return manager.phones.device(link.deviceId(avd.id))?.state == .unauthorized
                ? "正在让模拟器信任这台电脑…" : "已启动，正在连接 adb…"
        case .stopping: return "正在停止…"
        default: return "已停止 · 在“\(link.known.name)”上运行，不占用这台 Mac"
        }
    }
}

// MARK: - Finding and pairing

/// The computers nearby, pairing with one, and whether this one may be used by others.
struct PeersSheet: View {
    let manager: DeviceManager
    @State private var address = ""
    @Environment(\.dismiss) private var dismiss

    private var peers: PeerStore { manager.peers }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let pairing = peers.pairing {
                PeerPairingView(peers: peers, pairing: pairing)
            } else {
                list
            }
        }
        .padding(20)
        .frame(width: 480)
        .onDisappear { peers.cancelPairing() }
        // Paired from here: on to the computer's page.
        .onChange(of: peers.lastPaired) { _, paired in
            guard let paired else { return }
            manager.selection = peers.links.first { $0.id == paired }?.tag
            dismiss()
        }
    }

    @ViewBuilder
    private var list: some View {
        Text("其他电脑").font(.headline)
        Text("和另一台开着 Emulator Shell 的电脑配对，就能在这里新建、启动和操作它上面的模拟器。")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 6) {
            Text("附近的电脑").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(spacing: 0) {
                if peers.nearby.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在查找。请在另一台电脑上打开 Emulator Shell，并开启下面的共享。").font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                }
                ForEach(Array(peers.nearby.enumerated()), id: \.element.id) { index, peer in
                    if index > 0 { Divider().padding(.leading, 12) }
                    HStack(spacing: 10) {
                        Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(peer.name).lineLimit(1)
                            Text(peer.addresses.joined(separator: "、")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Button("配对") { peers.pair(with: peer) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
        }
        HStack(spacing: 8) {
            TextField("地址", text: $address, prompt: Text("没有找到？输入 IP 地址"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit(pairWithAddress)
            Button("配对", action: pairWithAddress).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        Divider()
        VStack(alignment: .leading, spacing: 4) {
            Toggle("允许其他电脑使用这台电脑的模拟器", isOn: Binding(get: { peers.isShared }, set: { peers.isShared = $0 }))
            Text(sharingHint).font(.caption).foregroundStyle(peers.serverProblem == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button("通过 SSH 添加 Linux 主机…") { manager.sheet = .remoteHost(nil) }.buttonStyle(.link)
            Spacer()
            Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private var sharingHint: String {
        if let problem = peers.serverProblem { return problem }
        guard peers.isShared else { return "关闭时，其他电脑找不到也连不上这台电脑。" }
        let port = peers.serverPort.map { "（端口 \($0)）" } ?? ""
        return "其他电脑能找到“\(peers.computerName)”\(port)，配对时要在这台电脑上允许。配对后，对方可以新建、启动和删除这里的模拟器。"
    }

    private func pairWithAddress() {
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        peers.pair(address: address)
    }
}

private struct PeerPairingView: View {
    let peers: PeerStore
    let pairing: PeerStore.Pairing

    var body: some View {
        VStack(spacing: 14) {
            switch pairing.step {
            case .connecting:
                ProgressView()
                Text("正在连接“\(pairing.name)”…")
            case let .comparing(digits):
                Text("请在“\(pairing.name)”上点“允许”").font(.headline)
                PairingDigits(digits: digits)
                Text("先确认那台电脑上显示的是同一组数字。配对后，双方都可以使用对方共享的模拟器。")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                Text("没有和“\(pairing.name)”配对").font(.headline)
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(isFailed ? "返回" : "取消") { peers.cancelPairing() }.keyboardShortcut(.cancelAction)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var isFailed: Bool { if case .failed = pairing.step { true } else { false } }
}

private struct PairingDigits: View {
    let digits: String

    var body: some View {
        Text("\(digits.prefix(3)) \(digits.dropFirst(3))")
            .font(.system(size: 40, weight: .semibold, design: .monospaced))
            .textSelection(.enabled)
            .accessibilityLabel(digits.map(String.init).joined(separator: " "))
    }
}

/// Asks this computer's user about another one that wants to pair, in a window of its own: the manager may be closed.
@MainActor
final class PeerQuestionWindow: NSObject, NSWindowDelegate {
    private let peers: PeerStore
    private var window: NSWindow?

    init(peers: PeerStore) {
        self.peers = peers
        super.init()
        peers.onIncoming = { [weak self] request in self?.show(request) }
    }

    private func show(_ request: PeerPairingRequest?) {
        window?.delegate = nil
        window?.close()
        window = nil
        guard let request else { return }
        let window = NSWindow(contentViewController: NSHostingController(rootView: PeerQuestion(peers: peers, request: request)))
        window.styleMask = [.titled, .closable]
        window.title = "配对请求"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self
        window.center()
        self.window = window
        // Not made key: a Return meant for something else must not allow it.
        window.orderFrontRegardless()
        NSApp.requestUserAttention(.criticalRequest)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        peers.refuse()
    }
}

private struct PeerQuestion: View {
    let peers: PeerStore
    let request: PeerPairingRequest

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: request.platform.symbol).font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
            Text("“\(request.name)”想和这台电脑配对").font(.headline).multilineTextAlignment(.center)
            PairingDigits(digits: request.digits)
            Text("只在那台电脑上显示同一组数字时才允许。允许后，它可以新建、启动、操作和删除这台电脑上的模拟器。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("不允许", role: .cancel) { peers.refuse() }.keyboardShortcut(.cancelAction)
                Button("允许") { peers.settle(true) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 380)
    }
}

// MARK: - Creating and editing

struct PeerFormSheet: View {
    let manager: DeviceManager
    let link: PeerLink
    @State private var form: AvdForm

    init(manager: DeviceManager, link: PeerLink, form: AvdForm) {
        self.manager = manager
        self.link = link
        _form = State(initialValue: form)
    }

    private var category: DeviceCategory {
        if let category = link.category(ofType: form.deviceTypeId) { return category }
        if case let .edit(id) = form.mode, let avd = link.avds.first(where: { $0.id == id }) { return avd.deviceCategory }
        return .phone
    }

    private var problem: String? {
        if form.name.trimmingCharacters(in: .whitespaces).isEmpty { return "请输入名称。" }
        if !form.isEdit, link.avds.contains(where: { $0.id == Avd.id(for: form.name) }) { return "那台电脑上已经有同名的模拟器。" }
        if link.images.first(where: { $0.id == form.imageId })?.status != .installed { return "请选择已下载的系统镜像。" }
        if [form.ramMB, form.dataGB, form.sdMB].contains(where: { UInt32($0) == nil }) { return "内存和存储要填数字。" }
        return nil
    }

    var body: some View {
        let installed = link.images.filter { $0.family == category.family && $0.status == .installed }
        VStack(alignment: .leading, spacing: 16) {
            Text(form.isEdit ? "编辑“\(link.known.name)”上的模拟器" : "在“\(link.known.name)”上新建模拟器").font(.headline)
            if link.catalog.deviceTypes.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取设备类型和系统镜像…").foregroundStyle(.secondary)
                }
                .task { link.loadCatalog() }
            } else {
                Form {
                    TextField("名称", text: Binding(get: { form.name }, set: { name in
                        guard name != form.name else { return }
                        form.name = name
                        form.nameTouched = true
                    }))
                    if form.isEdit {
                        LabeledContent("设备类型", value: link.catalog.deviceTypes.first { $0.id == form.deviceTypeId }?.name ?? form.deviceTypeId)
                    } else {
                        Picker("设备类型", selection: Binding(get: { form.deviceTypeId }, set: { link.setType($0, in: &form) })) {
                            ForEach(DeviceCategory.allCases) { category in
                                let types = link.catalog.deviceTypes.filter { $0.category == category.rawValue }
                                if !types.isEmpty { Section(category.title) { ForEach(types, id: \.id) { Text($0.name).tag($0.id) } } }
                            }
                        }
                    }
                    LabeledContent("系统镜像") {
                        VStack(alignment: .leading, spacing: 6) {
                            Picker("系统镜像", selection: $form.imageId) {
                                if !installed.contains(where: { $0.id == form.imageId }) {
                                    Text(installed.isEmpty ? "没有已下载的\(category.title)镜像" : "请选择").tag(form.imageId)
                                }
                                ForEach(installed) { Text("\($0.apiLabel) · \($0.kindLabel)").tag(Optional($0.id)) }
                            }
                            .labelsHidden()
                            Button("下载其他系统镜像…") {
                                manager.peerFormUnderImages = form
                                manager.sheet = .peerImages(link)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    TextField("内存（MB）", text: $form.ramMB)
                    TextField("内部存储（GB）", text: $form.dataGB)
                    TextField("SD 卡（MB）", text: $form.sdMB).disabled(form.isEdit)
                    Picker("图形", selection: $form.hostGpu) {
                        Text("那台电脑的 GPU（推荐）").tag(true)
                        Text("软件渲染").tag(false)
                    }
                    Picker("启动方式", selection: $form.coldBoot) {
                        Text("快速启动（保存快照）").tag(false)
                        Text("每次冷启动").tag(true)
                    }
                    Picker("初始方向", selection: $form.landscape) {
                        Text("竖屏").tag(false)
                        Text("横屏").tag(true)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .onAppear { if form.name.isEmpty, !form.isEdit { fillIn() } }
            }
            HStack {
                if link.busy.contains("form") {
                    ProgressView().controlSize(.small)
                    Text(form.isEdit ? "正在保存…" : "正在创建…").foregroundStyle(.secondary)
                } else if let problem, !link.catalog.deviceTypes.isEmpty {
                    Text(problem).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消", role: .cancel) { manager.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(form.isEdit ? "保存" : "创建") { link.submit(form) { manager.sheet = nil } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || link.busy.contains("form") || link.state != .online)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func fillIn() {
        let types = link.catalog.deviceTypes
        let type = types.first { $0.id == form.deviceTypeId } ?? types.first { $0.category == DeviceCategory.phone.rawValue } ?? types.first
        if let type { link.setType(type.id, in: &form) }
    }
}

/// The system images on a paired computer, and those it can download.
struct PeerImagesSheet: View {
    let manager: DeviceManager
    let link: PeerLink
    @State private var showPreview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("“\(link.known.name)”上的系统镜像").font(.headline)
                Spacer()
                if link.loadingCatalog {
                    ProgressView().controlSize(.small)
                    Text("正在获取列表…").font(.caption).foregroundStyle(.secondary)
                }
                Toggle("显示预览版", isOn: $showPreview)
            }
            Table(link.images.filter { (showPreview || !$0.isPreview) && $0.family != .other }) {
                TableColumn("版本") { Text($0.apiLabel).fontWeight(.semibold) }.width(min: 110, ideal: 140)
                TableColumn("类型") { Text($0.kindLabel) }
                TableColumn("") { image in
                    if let download = link.remote.downloads.first(where: { $0.package == image.id }) {
                        HStack(spacing: 8) {
                            ProgressView(value: min(max(download.progress, 0), 1))
                            Text("\(Int(download.progress * 100))%").font(.caption).monospacedDigit().frame(width: 34, alignment: .trailing)
                        }
                    } else if image.status == .installed {
                        Text("已下载").foregroundStyle(.secondary)
                    } else {
                        Button("下载") { link.download(image.id) }.controlSize(.small).disabled(link.state != .online)
                    }
                }
                .width(min: 120, ideal: 150)
            }
            .frame(height: 380)
            HStack {
                Text("镜像下载到那台电脑上，不占用这台 Mac 的空间。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") {
                    let form = manager.peerFormUnderImages
                    manager.peerFormUnderImages = nil
                    manager.sheet = form.map { .peerForm(link, $0) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear { link.loadCatalog(refresh: true) }
    }
}
