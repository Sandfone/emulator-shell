import Foundation

/// What the new/edit sheet edits. Sizes are strings so half-typed values survive.
struct AvdForm {
    enum Mode: Equatable { case create, edit(String) }

    var mode: Mode = .create
    var name = ""
    /// Once the name is typed in, changing the device type no longer renames.
    var nameTouched = false
    var deviceTypeId = "pixel_10_pro"
    var imageId: String?
    var ramMB = "2048"
    var dataGB = "6"
    var sdMB = "512"
    var hostGpu = true
    var coldBoot = false
    var cameraBack = "virtualscene"
    var cameraFront = "emulated"
    var landscape = false

    var isEdit: Bool { mode != .create }
}

/// What the managers of every platform do with AVDs: only through the state both classes have.
extension DeviceManager {
    func deviceType(of avd: Avd) -> DeviceType? {
        deviceTypes.first { $0.id == avd.deviceTypeId }
    }

    func category(of avd: Avd) -> DeviceCategory {
        if let type = deviceType(of: avd) { return type.category }
        let tag = (avd.config["tag.id"] ?? "") + (avd.sysdir ?? "")
        if tag.contains("wear") { return .wear }
        if tag.contains("tv") { return .tv }
        if tag.contains("automotive") { return .auto }
        return avd.isLandscape ? .tablet : .phone
    }

    func image(of avd: Avd) -> SystemImage? {
        images.first { $0.sysdir == avd.sysdir || $0.sysdir == (avd.sysdir ?? "") + "/" }
    }

    /// Keys and text reach the guest through the emulator's virtual keyboard, which only exists with
    /// `hw.keyboard=yes`. avdmanager leaves it off (Android Studio turns it on), and gRPC `sendKey` then
    /// succeeds without delivering anything.
    func enableKeyboard(_ avd: Avd) throws -> Avd {
        let url = avd.folder.appendingPathComponent("config.ini")
        var config = try IniFile(contentsOf: url)
        config["hw.keyboard"] = "yes"
        try config.write(to: url)
        Log.info("enabled hw.keyboard for \(avd.id)")
        var updated = avd
        updated.config = config.values
        if let index = avds.firstIndex(where: { $0.id == avd.id }) { avds[index] = updated }
        return updated
    }

    static func canBind(_ port: Int) -> Bool {
        let fd = socket(AF_INET, streamSocket, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } == 0
        }
    }

    func newForm(deviceTypeId: String = "pixel_10_pro") -> AvdForm {
        var form = AvdForm()
        let type = deviceTypes.first { $0.id == deviceTypeId } ?? deviceTypes.first
        form.deviceTypeId = type?.id ?? deviceTypeId
        form.name = uniqueName(type?.name ?? "Pixel 10 Pro")
        form.landscape = type?.category.isLandscape ?? false
        form.imageId = defaultImage(for: type?.category ?? .phone)?.id
        return form
    }

    func editForm(for avd: Avd) -> AvdForm {
        var form = AvdForm()
        form.mode = .edit(avd.id)
        form.name = avd.name
        form.nameTouched = true
        form.deviceTypeId = avd.deviceTypeId ?? ""
        form.imageId = image(of: avd)?.id
        form.ramMB = avd.config["hw.ramSize"]?.replacingOccurrences(of: "M", with: "") ?? "2048"
        form.dataGB = (formatConfigSize(avd.config["disk.dataPartition.size"]) ?? "6").replacingOccurrences(of: " GB", with: "")
        form.sdMB = (formatConfigSize(avd.config["sdcard.size"]) ?? "512").replacingOccurrences(of: " MB", with: "")
        form.hostGpu = !["swiftshader_indirect", "swiftshader", "swangle", "swangle_indirect", "lavapipe"].contains(avd.config["hw.gpu.mode"] ?? "")
        form.coldBoot = avd.isColdBoot
        form.cameraBack = avd.config["hw.camera.back"] ?? "virtualscene"
        form.cameraFront = avd.config["hw.camera.front"] ?? "emulated"
        form.landscape = avd.isLandscape
        return form
    }

    func setType(_ id: String, in form: inout AvdForm) {
        form.deviceTypeId = id
        guard let type = deviceTypes.first(where: { $0.id == id }) else { return }
        if !form.nameTouched { form.name = uniqueName(type.name) }
        form.landscape = type.category.isLandscape
        if images.first(where: { $0.id == form.imageId })?.family != type.category.family { form.imageId = defaultImage(for: type.category)?.id }
    }

    func uniqueName(_ base: String) -> String {
        var name = base, number = 2
        while avds.contains(where: { $0.id == Avd.id(for: name) }) {
            name = "\(base) \(number)"
            number += 1
        }
        return name
    }

    /// The newest installed image a device category can run, on this Mac's processor.
    func defaultImage(for category: DeviceCategory) -> SystemImage? {
        let usable = images.filter { $0.family == category.family && $0.status == .installed && $0.runsOnThisMac }
        return usable.first { !$0.isPreview } ?? usable.first
    }

    func nameError(_ form: AvdForm) -> String? {
        let id = Avd.id(for: form.name)
        if form.name.trimmingCharacters(in: .whitespaces).isEmpty { return "请输入名称。" }
        if case .edit = form.mode { return nil }
        if id.isEmpty { return "名称需要包含英文字母或数字。" }
        if avds.contains(where: { $0.id == id }) { return "已有名为“\(id)”的模拟器。" }
        return nil
    }

    func create(_ form: AvdForm) async throws -> String {
        guard let image = images.first(where: { $0.id == form.imageId }) else { throw ShellError("没有选择系统镜像") }
        let id = Avd.id(for: form.name)
        let sd = Int(form.sdMB) ?? 512
        // avdmanager asks whether to make a custom hardware profile; "no" keeps the device definition's.
        _ = try await Sdk.run("avdmanager", ["create", "avd", "-n", id, "-k", image.package, "-d", form.deviceTypeId, "-c", "\(sd)M"],
                              input: "no\n")
        guard let avd = Avd.loadAll().first(where: { $0.id == id }) else { throw ShellError("avdmanager 没有创建 \(id)") }
        try apply(form, to: avd, creating: true)
        return id
    }

    func apply(_ form: AvdForm, to avd: Avd, creating: Bool) throws {
        let url = avd.folder.appendingPathComponent("config.ini")
        var config = try IniFile(contentsOf: url)
        config["avd.ini.displayname"] = form.name.trimmingCharacters(in: .whitespaces)
        config["hw.ramSize"] = String(Int(form.ramMB) ?? 2048)
        config["disk.dataPartition.size"] = "\(Int(form.dataGB) ?? 6)G"
        config["hw.gpu.mode"] = form.hostGpu ? "host" : "swiftshader_indirect"
        config["fastboot.forceColdBoot"] = form.coldBoot ? "yes" : "no"
        config["hw.camera.back"] = form.cameraBack
        config["hw.camera.front"] = form.cameraFront
        config["hw.initialOrientation"] = form.landscape ? "landscape" : "portrait"
        config["hw.keyboard"] = "yes"
        if let image = images.first(where: { $0.id == form.imageId }) {
            // avdmanager writes PlayStore.enabled=no even for Google Play images, which hides the Play Store.
            config["PlayStore.enabled"] = image.tag.contains("playstore") ? "true" : "false"
            if image.sysdir != avd.sysdir {
                config["image.sysdir.1"] = image.sysdir
                config["tag.id"] = image.tag
                config["abi.type"] = image.abi
            }
            // The emulator goes by `hw.cpu.arch`, and refuses an image for another processor than it names.
            config["hw.cpu.arch"] = image.cpuArch
        }
        if creating, config["skin.path"] == nil || config["skin.name"] == nil,
           let skin = deviceTypes.first(where: { $0.id == form.deviceTypeId })?.skinPath {
            config["skin.name"] = skin.lastPathComponent
            config["skin.path"] = skin.path
            config["showDeviceFrame"] = "yes"
        }
        try config.write(to: url)
    }

    func imageProblem(_ form: AvdForm, category: DeviceCategory) -> String? {
        guard let image = images.first(where: { $0.id == form.imageId }), image.family == category.family else {
            return "还没有安装\(category.title)可用的系统镜像。"
        }
        if let progress = downloads[image.id] { return "正在下载 \(image.apiLabel)（\(Int(progress * 100))%）…" }
        if image.status == .broken { return "这个镜像目录是空的，安装没有完成。重新下载后才能使用。" }
        if image.status == .available { return "这个镜像还没有下载。" }
        if !image.runsOnThisMac { return "这个镜像是 \(image.platformLabel) 平台的，\(HostPlatform.computer)（\(HostPlatform.chip)）运行不了。请换一个 \(HostPlatform.label) 平台的镜像。" }
        return nil
    }

    /// Creates or changes an AVD as `form` says; returns a new one's id.
    func save(_ form: AvdForm) async throws -> String? {
        switch form.mode {
        case .create:
            let id = try await create(form)
            reload()
            note = nil
            return id
        case let .edit(id):
            guard let avd = avds.first(where: { $0.id == id }) else { return nil }
            try apply(form, to: avd, creating: false)
            reload()
            note = "已保存。改动在下次启动时生效。"
            return nil
        }
    }

    /// For another AVD like this one, without its data.
    func copyForm(of avd: Avd) -> AvdForm {
        var form = editForm(for: avd)
        form.mode = .create
        form.name = uniqueName("\(avd.name) 副本")
        return form
    }

    /// Deletes the user data and snapshots, as a factory reset; the next boot starts like a new device.
    func wipe(_ avd: Avd) {
        eraseData(of: avd)
        note = "数据已擦除，下次启动会像新机一样开机。"
        measureSizes()
    }

    func delete(_ avd: Avd) {
        busy.insert(avd.id)
        Task {
            defer { busy.remove(avd.id) }
            do {
                _ = try await Sdk.run("avdmanager", ["delete", "avd", "-n", avd.id])
                note = nil
                reload()
            } catch {
                errorMessage = "无法删除“\(avd.name)”：\(error.localizedDescription)"
            }
        }
    }

    func eraseData(of avd: Avd) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: avd.folder.path)) ?? []
        for name in names where name.hasPrefix("userdata-qemu.img") || name.hasPrefix("cache.img") || name == "snapshots" {
            try? fm.removeItem(at: avd.folder.appendingPathComponent(name))
        }
    }
}

// MARK: - System images

extension DeviceManager {
    func download(_ image: SystemImage) {
        guard downloads[image.id] == nil else { return }
        downloads[image.id] = 0
        let package = image.package
        downloadTasks[image.id] = Task {
            defer {
                downloads[image.id] = nil
                downloadTasks[image.id] = nil
            }
            do {
                // An interrupted install leaves an empty folder that sdkmanager treats as installed.
                let folder = image.folder
                if image.status == .broken, (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                    try FileManager.default.removeItem(at: folder)
                }
                _ = try await Sdk.run("sdkmanager", ["--install", package], input: String(repeating: "y\n", count: 8)) { line in
                    guard let range = line.range(of: #"[0-9]+(?=%)"#, options: .regularExpression),
                          let percent = Double(line[range]) else { return }
                    Task { @MainActor in
                        if self.downloads[image.id] != nil { self.downloads[image.id] = percent / 100 }
                    }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = "无法下载 \(image.apiLabel)：\(error.localizedDescription)"
            }
            rescanImages()
            measureSizes()
        }
    }

    func cancelDownload(_ image: SystemImage) {
        downloadTasks[image.id]?.cancel()
    }

    func isInUse(_ image: SystemImage) -> Bool {
        avds.contains { $0.sysdir == image.sysdir }
    }

    func uninstall(_ image: SystemImage) {
        busy.insert(image.id)
        Task {
            defer { busy.remove(image.id) }
            do {
                _ = try await Sdk.run("sdkmanager", ["--uninstall", image.package])
            } catch {
                errorMessage = "无法删除 \(image.apiLabel)：\(error.localizedDescription)"
            }
            rescanImages()
        }
    }
}

#if canImport(Darwin)
let streamSocket = SOCK_STREAM
#else
let streamSocket = Int32(SOCK_STREAM.rawValue)
#endif

/// The local ports and ids of emulators that run on other computers.
@MainActor
enum RemoteDevices {
    static let idPrefix = "device:remote:"
    static let ports = 15555...15755
    static var takenPorts: Set<Int> = []
}
