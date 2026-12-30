import CGtk
import Foundation

/// Finds the Emulator Shells on the network and makes this one found: as on the Mac, but through Avahi. Everything
/// happens on the main thread, whose GLib loop delivers D-Bus.
final class PeerDiscovery: @unchecked Sendable {
    struct Found: Hashable, Sendable {
        let id: PeerID
        let name: String
        let port: Int
        let addresses: [String]
    }

    private struct Service { let id: PeerID, name: String, address: String, port: Int }
    private static let type = "_emulator-shell._tcp"

    private let onChange: @Sendable ([Found]) -> Void
    private let bus: OpaquePointer?
    private var group: UnsafeMutablePointer<CChar>?
    private var subscription: guint = 0
    /// By network, name and domain; nil until resolved.
    private var services: [String: Service?] = [:]
    private var last: [Found] = []

    init(onChange: @escaping @Sendable ([Found]) -> Void) {
        self.onChange = onChange
        var error: UnsafeMutablePointer<GError>?
        bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nil, &error)
        report(error, "cannot reach D-Bus")
    }

    private func report(_ error: UnsafeMutablePointer<GError>?, _ what: String) {
        guard let error else { return }
        Log.error("\(what): \(String(cString: error.pointee.message))")
        g_error_free(error)
    }

    func announce(name: String, id: PeerID, port: Int) {
        withdraw()
        guard let bus else { return }
        var label = name
        while label.utf8.count > 63 { label.removeLast() }
        var error: UnsafeMutablePointer<GError>?
        let records: [String] = ["id=\(id.hex)", "v=\(PeerServer.protocolVersion)"]
        var txt: [UnsafePointer<CChar>?] = records.map { UnsafePointer(strdup($0)!) }
        txt.append(nil)
        group = es_avahi_publish(bus, label, Self.type, guint16(port), &txt, &error)
        txt.forEach { free(UnsafeMutableRawPointer(mutating: $0)) }
        report(error, "cannot announce this computer")
    }

    func withdraw() {
        guard let bus, let group else { return }
        es_avahi_withdraw(bus, group)
        g_free(group)
        self.group = nil
    }

    func browse() {
        guard let bus, subscription == 0 else { return }
        var error: UnsafeMutablePointer<GError>?
        subscription = es_avahi_browse(bus, Self.type, { added, interface, network, name, type, domain, data in
            guard let name, let type, let domain, let data else { return }
            Unmanaged<PeerDiscovery>.fromOpaque(data).takeUnretainedValue()
                .browsed(added: added != 0, interface: interface, network: network, name: String(cString: name),
                         type: String(cString: type), domain: String(cString: domain))
        }, Unmanaged.passUnretained(self).toOpaque(), &error)
        report(error, "cannot look for other computers")
    }

    /// Ends everything; must come before the last reference goes.
    func stop() {
        withdraw()
        if let bus, subscription != 0 { g_dbus_connection_signal_unsubscribe(bus, subscription) }
        subscription = 0
        services = [:]
    }

    private final class Request {
        let discovery: PeerDiscovery, key: String, name: String
        init(_ discovery: PeerDiscovery, key: String, name: String) { (self.discovery, self.key, self.name) = (discovery, key, name) }
    }

    private func browsed(added: Bool, interface: Int32, network: Int32, name: String, type: String, domain: String) {
        let key = "\(interface)/\(name).\(domain)"
        guard added else {
            services[key] = nil
            return changed()
        }
        services[key] = .some(nil)
        es_avahi_resolve(bus, interface, network, name, type, domain, { address, port, txt, data in
            let request = Unmanaged<Request>.fromOpaque(data!).takeRetainedValue()
            var fields: [String: String] = [:]
            var next = txt
            while let record = next?.pointee {
                let entry = String(cString: record).split(separator: "=", maxSplits: 1)
                if entry.count == 2 { fields[entry[0].lowercased()] = String(entry[1]) }
                next = next?.advanced(by: 1)
            }
            guard let address, fields["v"] == String(PeerServer.protocolVersion), let id = fields["id"].flatMap(PeerID.init(hex:)),
                  // Gone meanwhile.
                  request.discovery.services[request.key] != nil else { return }
            request.discovery.services[request.key] = Service(id: id, name: request.name, address: String(cString: address), port: Int(port))
            request.discovery.changed()
        }, Unmanaged.passRetained(Request(self, key: key, name: name)).toOpaque())
    }

    private func changed() {
        var found: [PeerID: Found] = [:]
        for case let service? in services.values {
            found[service.id] = Found(id: service.id, name: service.name, port: service.port,
                                      addresses: Set((found[service.id]?.addresses ?? []) + [service.address]).sorted())
        }
        let list = found.values.sorted { $0.id.hex < $1.id.hex }
        guard list != last else { return }
        last = list
        onChange(list)
    }
}
