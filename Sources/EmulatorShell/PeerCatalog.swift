import Foundation

extension PeerAvd {
    var deviceCategory: DeviceCategory { DeviceCategory(rawValue: category) ?? .phone }
    var model: MirroredModel {
        MirroredModel(type: form.deviceTypeID, width: width == 0 ? 1080 : Int(width), height: height == 0 ? 2400 : Int(height))
    }
}

/// An image in a peer's catalogue, with this app's names for it.
private func systemImage(_ image: Emulatorshell_Peer_V1_SystemImage) -> SystemImage? {
    let parts = image.package.split(separator: ";").map(String.init)
    guard parts.count == 4 else { return nil }
    return SystemImage(apiFolder: parts[1], tag: parts[2], abi: parts[3], status: image.installed ? .installed : .available,
                       description: image.description_p)
}

extension PeerLink {
    var images: [SystemImage] { catalog.images.compactMap(systemImage) }

    func category(ofType id: String) -> DeviceCategory? {
        catalog.deviceTypes.first { $0.id == id }.flatMap { DeviceCategory(rawValue: $0.category) }
    }

    func defaultImage(for category: DeviceCategory) -> String? {
        let fitting = images.filter { $0.family == category.family && $0.status == .installed }
        return (fitting.first { !$0.isPreview } ?? fitting.first)?.id
    }

    func uniqueName(_ base: String) -> String {
        let taken = Set(avds.flatMap { [$0.name, $0.id] })
        return ([base] + (2...99).map { "\(base) \($0)" }).first { !taken.contains($0) && !taken.contains(Avd.id(for: $0)) } ?? base
    }

    func setType(_ id: String, in form: inout AvdForm) {
        form.deviceTypeId = id
        guard let type = catalog.deviceTypes.first(where: { $0.id == id }), let category = category(ofType: id) else { return }
        if !form.nameTouched { form.name = uniqueName(type.name) }
        form.landscape = category.isLandscape
        if images.first(where: { $0.id == form.imageId })?.family != category.family { form.imageId = defaultImage(for: category) }
    }
}
