import Foundation
import Testing
@testable import AllPlayCore

private let description = """
<root><device><friendlyName>Room TV</friendlyName><serviceList><service>
<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/avt</controlURL>
</service></serviceList></device></root>
"""

private func dlna(_ port: Int) -> TVEndpoint {
    .dlna(DLNADescription(name: "Room TV", avTransport: URL(string: "http://192.0.2.5:\(port)/avt")!))
}

/// Answers only the given addresses, each with a status and body. Everything else is unreachable.
private func network(_ answers: [String: (Int, String)]) -> FakeTransport {
    FakeTransport { r in
        guard let (status, body) = answers[r.url.absoluteString] else { throw URLError(.cannotConnectToHost) }
        return HTTPResponse(status: status, body: Data(body.utf8))
    }
}

private func probe(_ transport: FakeTransport, typed: String = "192.0.2.5", txt: [String: String] = [:], ports: [Int] = [], ssdp: [String] = []) async throws -> FindResult {
    let found = ssdp.map { URL(string: $0)! }
    return await TVFinder(transport: transport, ssdp: { _ in found }).probe(try TVAddress.parse(typed), txt: txt, ports: ports)
}

@Suite struct TVFinderTests {
    @Test(arguments: [(" 192.0.2.5 ", nil), ("http://192.0.2.5/", nil), ("192.0.2.5:52266", 52266), ("192.0.2.5：52266", 52266)] as [(String, Int?)])
    func parsesTypedAddresses(typed: String, port: Int?) throws {
        #expect(try TVAddress.parse(typed) == TVAddress(host: "192.0.2.5", port: port))
    }

    @Test(arguments: ["", "room tv", "192.0.2.5:99999", "192.0.2.5:abc"])
    func rejectsOtherText(typed: String) {
        #expect(throws: TVError.badAddress) { try TVAddress.parse(typed) }
    }

    @Test func dlnaFoundThroughSSDP() async throws {
        let result = try await probe(network(["http://192.0.2.5:8123/x.xml": (200, description)]), ssdp: ["http://192.0.2.5:8123/x.xml"])
        #expect(result.endpoints == [dlna(8123)])
    }

    @Test func dlnaFoundByGuessing() async throws {
        let result = try await probe(network(["http://192.0.2.5:49152/description.xml": (200, description)]))
        #expect(result.endpoints == [dlna(49152)])
    }

    @Test func leboPortOrder() {
        let txt = ["airplay": "52245", "lelinkport": "52245", "remote": "52300", "port": "1"]
        #expect(TVFinder.leboPorts(typed: 7000, txt: txt, announced: [6000, 7000]) == [7000, 6000, 52245, 52300, 52266])
        #expect(TVFinder.leboPorts(typed: nil, txt: [:], announced: []) == [52266, 7000])
    }

    @Test func leboNeedsAnAnswer() async throws {
        let result = try await probe(network(["http://192.0.2.5:7000/server-info": (404, "")]))
        #expect(result.endpoints == [.lebo(host: "192.0.2.5", port: 7000)])
        #expect(result.log.contains { $0.contains("7000") && $0.contains("404") })
        #expect(result.log.contains { $0.contains("52266") && $0.contains("no answer") })
        #expect(try await probe(network([:])).endpoints.isEmpty)
    }

    @Test func likeliestLeboPortComesFirst() async throws {
        let plist = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>model</key><string>x</string></dict></plist>"
        let result = try await probe(network(["http://192.0.2.5:49152/server-info": (404, ""), "http://192.0.2.5:7000/server-info": (200, plist),
                                              "http://192.0.2.5:52266/server-info": (200, "<html>Welcome</html>")]), typed: "192.0.2.5:49152")
        #expect(result.endpoints == [7000, 52266, 49152].map { .lebo(host: "192.0.2.5", port: $0) })
    }

    @Test func triesTheAnnouncedPort() async throws {
        let result = try await probe(network(["http://192.0.2.5:6123/server-info": (200, "")]), ports: [6123])
        #expect(result.endpoints == [.lebo(host: "192.0.2.5", port: 6123)])
    }

    @Test func dlnaListedFirst() async throws {
        let result = try await probe(network(["http://192.0.2.5:52266/server-info": (200, ""), "http://192.0.2.5:49153/rootDesc.xml": (200, description)]))
        #expect(result.endpoints == [dlna(49153), .lebo(host: "192.0.2.5", port: 52266)])
    }

    @Test func logLeavesOutTheTVsName() async throws {
        let result = try await probe(network(["http://192.0.2.5:49152/description.xml": (200, description)]))
        #expect(!result.log.contains { $0.contains("Room TV") })
    }

    @Test func linkProblems() async {
        let url = URL(string: "https://jellyfin.example/v")!
        #expect(await linkProblem(url, transport: FakeTransport()) == nil)
        #expect(await linkProblem(url, transport: FakeTransport { _ in HTTPResponse(status: 404, body: Data()) }) == "this iPhone got HTTP 404")
        #expect(await linkProblem(url, transport: FakeTransport { _ in throw URLError(.cannotConnectToHost) }) == "this iPhone couldn't reach it either")
    }
}
