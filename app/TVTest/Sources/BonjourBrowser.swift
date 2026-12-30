import Combine
import Foundation

struct FoundTV: Identifiable, Equatable {
    var name: String
    var host: String
    var txt: [String: String]
    var ports: [Int]
    var id: String { host }
}

/// Lists TVs that announce themselves on this network.
@MainActor
final class BonjourBrowser: NSObject, ObservableObject {
    @Published private(set) var tvs: [FoundTV] = []
    private var browsers: [NetServiceBrowser] = []
    private var resolving: [NetService] = []

    func start() {
        guard browsers.isEmpty else { return }
        browsers = ["_leboremote._tcp.", "_airplay._tcp."].map { type in
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.searchForServices(ofType: type, inDomain: "local.")
            return browser
        }
    }

    private func add(_ service: NetService) {
        guard let host = service.addresses?.lazy.compactMap(Self.ipv4).first else { return }
        let txt = service.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        let new = FoundTV(name: service.name, host: host, txt: txt.compactMapValues { String(data: $0, encoding: .utf8) },
                          ports: service.port > 0 ? [service.port] : [])
        // A TV may announce itself both ways; what each says about ports is kept.
        if let i = tvs.firstIndex(where: { $0.host == host }) {
            tvs[i].txt.merge(new.txt) { old, _ in old }
            tvs[i].ports += new.ports.filter { !tvs[i].ports.contains($0) }
        } else {
            tvs.append(new)
        }
    }

    private static func ipv4(_ data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard raw.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            var address = raw.loadUnaligned(as: sockaddr_in.self)
            guard address.sin_family == sa_family_t(AF_INET) else { return nil }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &address.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
            return String(cString: text)
        }
    }
}

// These are called on the main run loop, where the browsers were started.
extension BonjourBrowser: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            resolving.append(service)
            service.delegate = self
            service.resolve(withTimeout: 5)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ service: NetService) {
        MainActor.assumeIsolated { add(service) }
    }
}
