import Foundation

/// Finds the port of this iPhone's own remote pairing service, which changes between reboots.
@MainActor
final class PortFinder: NSObject {
    private static let usualPort: UInt16 = 49152

    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var own: UInt16?
    private var others: [UInt16] = []

    /// Ports to try, most likely first. Other devices on the network advertise the same service.
    static func find(timeout: TimeInterval = 4) async -> [UInt16] {
        let finder = PortFinder()
        finder.browser.delegate = finder
        finder.browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        let deadline = Date.now.addingTimeInterval(timeout)
        while finder.own == nil, Date.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        // These delegates are not weak, and stopping still calls them after this returns.
        finder.browser.delegate = nil
        finder.browser.stop()
        for service in finder.services {
            service.delegate = nil
            service.stop()
        }

        var ports: [UInt16] = []
        for port in [finder.own, usualPort].compactMap({ $0 }) + finder.others.prefix(2)
        where !ports.contains(port) {
            ports.append(port)
        }
        return ports
    }

    private func resolved(_ service: NetService) {
        guard let port = UInt16(exactly: service.port), port != 0 else { return }
        let addresses = Set((service.addresses ?? []).compactMap { Self.hostName(of: $0) })
        if addresses.isDisjoint(with: Self.localHosts()) {
            others.append(port)
        } else {
            own = port
        }
    }

    private static func hostName(of address: Data) -> String? {
        address.withUnsafeBytes { bytes in
            guard bytes.count >= MemoryLayout<sockaddr>.size,
                  let base = bytes.baseAddress else { return nil }
            return host(base.assumingMemoryBound(to: sockaddr.self), length: socklen_t(bytes.count))
        }
    }

    private static func host(_ address: UnsafePointer<sockaddr>, length: socklen_t) -> String? {
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, length, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(cString: name)
    }

    private static func localHosts() -> Set<String> {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var hosts: Set<String> = []
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let address = entry.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            if let host = host(address, length: socklen_t(address.pointee.sa_len)) {
                hosts.insert(host)
            }
        }
        return hosts
    }
}

// NetService delivers on the run loop it was started on, which is the main one.
extension PortFinder: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool
    ) {
        MainActor.assumeIsolated {
            services.append(service)
            service.delegate = self
            service.resolve(withTimeout: 3)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated { resolved(sender) }
    }
}

/// Lets the phone find this app under Settings, Privacy & Security, Developer Mode.
@MainActor
final class PairingAdvertiser {
    private var service: NetService?

    func start(_ offer: Core.PairingOffer) {
        let service = NetService(
            domain: "", type: "_remotepairing-pairable-host._tcp.", name: offer.identifier, port: offer.port
        )
        service.setTXTRecord(NetService.data(fromTXTRecord: offer.txt.mapValues { Data($0.utf8) }))
        service.publish()
        self.service = service
    }

    func stop() {
        service?.stop()
        service = nil
    }
}
