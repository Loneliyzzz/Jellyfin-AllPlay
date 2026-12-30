import Foundation

/// An address as shown on a TV's screen, perhaps with a port.
public struct TVAddress: Equatable, Sendable {
    public var host: String
    public var port: Int?

    public init(host: String, port: Int?) {
        self.host = host
        self.port = port
    }

    public static func parse(_ typed: String) throws -> TVAddress {
        // A Chinese keyboard types a wide colon.
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "：", with: ":")
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        text = String(text.prefix { $0 != "/" })
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard let host = parts.first, host.contains("."), parts.count <= 2,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { throw TVError.badAddress }
        guard parts.count == 2 else { return TVAddress(host: host, port: nil) }
        guard let port = Int(parts[1]), (1...65535).contains(port) else { throw TVError.badAddress }
        return TVAddress(host: host, port: port)
    }
}

public enum TVEndpoint: Equatable, Sendable {
    case dlna(DLNADescription)
    case lebo(host: String, port: Int)
}

public struct FindResult: Sendable {
    public var endpoints: [TVEndpoint]
    public var log: [String]
}

/// Works out how a TV at a known address can be controlled.
public struct TVFinder: Sendable {
    private let transport: HTTPTransport
    private let ssdp: @Sendable (String) async -> [URL]

    public init(transport: HTTPTransport, ssdp: @escaping @Sendable (String) async -> [URL] = { await SSDPProbe.locations(host: $0) }) {
        self.transport = transport
        self.ssdp = ssdp
    }

    /// - Parameter ports: Ports the TV announced itself on.
    public func probe(_ a: TVAddress, txt: [String: String], ports: [Int] = []) async -> FindResult {
        async let dlna = findDLNA(a)
        async let lebo = findLebo(a, txt, ports)
        let results = await [dlna, lebo]
        return FindResult(endpoints: results.flatMap(\.0), log: results.flatMap(\.1))
    }

    /// The ports a LeBo receiver may use, likeliest first.
    static func leboPorts(typed: Int?, txt: [String: String], announced: [Int]) -> [Int] {
        let listed = ["airplay", "lelinkport", "remote"].compactMap { txt[$0].flatMap(Int.init) }
        return ([typed].compactMap { $0 } + announced + listed + [52266, 7000]).reduce(into: []) { ports, port in
            if !ports.contains(port) { ports.append(port) }
        }
    }

    private func findDLNA(_ a: TVAddress) async -> ([TVEndpoint], [String]) {
        let announced = await ssdp(a.host)
        var log = ["DLNA search: \(announced.isEmpty ? "no answer" : announced.map(\.absoluteString).joined(separator: ", "))"]
        // Without an answer these are only common places to look.
        let guesses = ([a.port].compactMap { $0 } + [49152, 49153, 49154]).flatMap { port in
            ["/description.xml", "/rootDesc.xml", "/"].compactMap { URL(string: "http://\(a.host):\(port)\($0)") }
        }
        let tried = await get(announced + guesses)
        for (url, response) in tried {
            guard let response else { log.append("DLNA \(url.absoluteString): no answer"); continue }
            if response.status == 200, let description = try? DLNADescription.parse(response.body, from: url) {
                log.append("DLNA \(url.absoluteString): found a TV")
                return ([.dlna(description)], log)
            }
            log.append("DLNA \(url.absoluteString): HTTP \(response.status), not a renderer")
        }
        return ([], log)
    }

    /// Every port that answers, likeliest first. Any web server answers something, so what it says decides the order.
    private func findLebo(_ a: TVAddress, _ txt: [String: String], _ announced: [Int]) async -> ([TVEndpoint], [String]) {
        let ports = Self.leboPorts(typed: a.port, txt: txt, announced: announced)
        let tried = await get(ports.compactMap { URL(string: "http://\(a.host):\($0)/server-info") })
        let log = tried.map { url, response in
            "LeBo port \(url.port ?? 0): \(response.map { "HTTP \($0.status)" } ?? "no answer")"
        }
        func rank(_ r: HTTPResponse) -> Int {
            if r.status == 200, (try? PropertyListSerialization.propertyList(from: r.body, format: nil)) is [String: Any] { return 0 }
            return r.status == 200 ? 1 : 2
        }
        let answered = tried.compactMap { url, response in response.map { (port: url.port ?? 80, rank: rank($0)) } }
        let sorted = (0...2).flatMap { rank in answered.filter { $0.rank == rank } }
        return (sorted.map { .lebo(host: a.host, port: $0.port) }, log)
    }

    /// Gets all of them at once; the results are in the order asked, nil where nothing answered.
    private func get(_ urls: [URL]) async -> [(URL, HTTPResponse?)] {
        await withTaskGroup(of: (Int, HTTPResponse?).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    (index, try? await transport.send(HTTPRequest(method: "GET", url: url, headers: ["User-Agent": "MediaControl/1.0"])))
                }
            }
            var responses = [HTTPResponse?](repeating: nil, count: urls.count)
            for await (index, response) in group { responses[index] = response }
            return Array(zip(urls, responses))
        }
    }
}
