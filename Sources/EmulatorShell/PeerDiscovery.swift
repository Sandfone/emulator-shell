import dnssd
import Foundation

/// Finds the Emulator Shells on the network and makes this one found (DNS-SD, see peer.proto).
final class PeerDiscovery: @unchecked Sendable {
    struct Found: Hashable, Sendable {
        let id: PeerID
        let name: String
        let port: Int
        /// Every IPv4 address it was announced with; which of them is reached fastest shows on connecting.
        let addresses: [String]
    }

    private static let type = "_emulator-shell._tcp"

    /// Everything below is used on it only.
    private let queue = DispatchQueue(label: "PeerDiscovery")
    private let onChange: @Sendable ([Found]) -> Void
    private var browser: DNSServiceRef?
    private var announcement: DNSServiceRef?
    private var services: [String: Service] = [:]
    private var last: [Found] = []

    init(onChange: @escaping @Sendable ([Found]) -> Void) { self.onChange = onChange }

    // MARK: - Being found

    func announce(name: String, id: PeerID, port: Int) {
        queue.async { [self] in
            stopAnnouncing()
            var txt = Data()
            for entry in ["id=\(id.hex)", "v=\(PeerServer.protocolVersion)"] { txt.append(UInt8(entry.utf8.count)); txt.append(contentsOf: entry.utf8) }
            // A service name is 63 bytes at most.
            var label = name
            while label.utf8.count > 63 { label.removeLast() }
            let error = txt.withUnsafeBytes {
                DNSServiceRegister(&announcement, 0, 0, label, Self.type, nil, nil, UInt16(port).bigEndian, UInt16($0.count), $0.baseAddress, { _, _, error, _, _, _, _ in
                    if error != 0 { Log.error("cannot announce this computer: DNS-SD error \(error)") }
                }, nil)
            }
            if error == 0, let announcement { DNSServiceSetDispatchQueue(announcement, queue) } else {
                Log.error("cannot announce this computer: DNS-SD error \(error)")
            }
        }
    }

    func withdraw() { queue.async { self.stopAnnouncing() } }

    private func stopAnnouncing() {
        if let announcement { DNSServiceRefDeallocate(announcement) }
        announcement = nil
    }

    // MARK: - Finding

    func browse() {
        queue.async { [self] in
            guard browser == nil else { return }
            let error = DNSServiceBrowse(&browser, 0, 0, Self.type, nil, { _, flags, interface, error, name, type, domain, context in
                guard error == 0, let name, let type, let domain, let context else { return }
                Unmanaged<PeerDiscovery>.fromOpaque(context).takeUnretainedValue()
                    .browsed(added: flags & kDNSServiceFlagsAdd != 0, interface: interface, name: String(cString: name),
                             type: String(cString: type), domain: String(cString: domain))
            }, Unmanaged.passUnretained(self).toOpaque())
            if error == 0, let browser { DNSServiceSetDispatchQueue(browser, queue) } else {
                Log.error("cannot look for other computers: DNS-SD error \(error)")
            }
        }
    }

    /// Ends everything; must come before the last reference goes.
    func stop() {
        queue.sync {
            stopAnnouncing()
            services.values.forEach { $0.stop() }
            services = [:]
            if let browser { DNSServiceRefDeallocate(browser) }
            browser = nil
        }
    }

    /// The same computer comes once per network it is on.
    private func browsed(added: Bool, interface: UInt32, name: String, type: String, domain: String) {
        let key = "\(interface)/\(name).\(domain)"
        services[key]?.stop()
        services[key] = nil
        if added {
            let service = Service(name: name, interface: interface, queue: queue) { [weak self] in self?.report() }
            services[key] = service
            service.resolve(type: type, domain: domain)
        }
        report()
    }

    private func report() {
        var found: [PeerID: Found] = [:]
        for service in services.values {
            guard let id = service.id, !service.addresses.isEmpty else { continue }
            let known = found[id]
            found[id] = Found(id: id, name: service.name, port: service.port,
                              addresses: Set((known?.addresses ?? []) + service.addresses).sorted())
        }
        let list = found.values.sorted { $0.id.hex < $1.id.hex }
        guard list != last else { return }
        last = list
        onChange(list)
    }

    /// One announced service on one network, being resolved for as long as it is there.
    private final class Service {
        let name: String
        private(set) var id: PeerID?
        private(set) var port = 0
        private(set) var addresses: Set<String> = []
        private let interface: UInt32
        private let queue: DispatchQueue
        private let changed: () -> Void
        private var resolving: DNSServiceRef?
        private var addressing: DNSServiceRef?

        init(name: String, interface: UInt32, queue: DispatchQueue, changed: @escaping () -> Void) {
            self.name = name
            self.interface = interface
            self.queue = queue
            self.changed = changed
        }

        private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

        func resolve(type: String, domain: String) {
            let error = DNSServiceResolve(&resolving, 0, interface, name, type, domain, { _, _, _, error, _, host, port, length, txt, context in
                guard error == 0, let host, let context else { return }
                Unmanaged<Service>.fromOpaque(context).takeUnretainedValue()
                    .resolved(host: String(cString: host), port: Int(UInt16(bigEndian: port)), txt: txt.map { Data(bytes: $0, count: Int(length)) } ?? Data())
            }, context)
            if error == 0, let resolving { DNSServiceSetDispatchQueue(resolving, queue) }
        }

        private func resolved(host: String, port: Int, txt: Data) {
            var fields: [String: String] = [:]
            var rest = txt[...]
            while let length = rest.popFirst() {
                let entry = String(decoding: rest.prefix(Int(length)), as: UTF8.self).split(separator: "=", maxSplits: 1)
                if entry.count == 2 { fields[entry[0].lowercased()] = String(entry[1]) }
                rest = rest.dropFirst(Int(length))
            }
            id = fields["v"] == String(PeerServer.protocolVersion) ? fields["id"].flatMap(PeerID.init(hex:)) : nil
            self.port = port
            addresses = []
            if let addressing { DNSServiceRefDeallocate(addressing) }
            addressing = nil
            let error = DNSServiceGetAddrInfo(&addressing, 0, interface, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host, { _, flags, _, error, _, address, _, context in
                guard error == 0, let address, let context, address.pointee.sa_family == sa_family_t(AF_INET) else { return }
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    var ip = $0.pointee.sin_addr
                    _ = inet_ntop(AF_INET, &ip, &text, socklen_t(text.count))
                }
                Unmanaged<Service>.fromOpaque(context).takeUnretainedValue()
                    .addressed(String(cString: text), added: flags & kDNSServiceFlagsAdd != 0)
            }, context)
            if error == 0, let addressing { DNSServiceSetDispatchQueue(addressing, queue) }
            changed()
        }

        private func addressed(_ address: String, added: Bool) {
            if added { addresses.insert(address) } else { addresses.remove(address) }
            changed()
        }

        func stop() {
            if let addressing { DNSServiceRefDeallocate(addressing) }
            if let resolving { DNSServiceRefDeallocate(resolving) }
            addressing = nil
            resolving = nil
        }
    }
}
