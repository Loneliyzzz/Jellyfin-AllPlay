import Foundation

/// One TCP connection that stays open between requests.
public protocol HeldConnection: Sendable {
    func send(_ r: HTTPRequest) async throws -> HTTPResponse
    var isOpen: Bool { get async }
    func close() async
}

/// Controls LeBo (乐播) receivers, which speak the first version of AirPlay's video protocol.
/// They stop playing when the connection that sent /play closes, so that one is held, and everything else uses others.
public actor LeboController: TVController {
    public nonisolated let proto = TVProtocol.lebo
    private let base: String
    private let held: HeldConnection
    private let transport: HTTPTransport
    private var started = false

    public init(host: String, port: Int, held: HeldConnection, transport: HTTPTransport) {
        base = "http://\(host):\(port)"
        self.held = held
        self.transport = transport
    }

    public func play(_ m: CastMedia) async throws {
        let body = "Content-Location: \(m.url.absoluteString)\nStart-Position: 0.0\n"
        var request = try request("POST", "/play", headers: ["Content-Type": "text/parameters"], body: Data(body.utf8))
        request.timeout = playTimeout
        try Self.check(await held.send(request), "play")
        started = true
    }

    public func pause() async throws { try await control("/rate?value=0") }
    public func resume() async throws { try await control("/rate?value=1") }
    public func seek(to seconds: Double) async throws { try await control("/scrub?position=\(max(0, seconds))") }

    public func stop() async throws {
        started = false
        let result: Result<Void, Error>
        do { result = .success(try await control("/stop")) } catch { result = .failure(error) }
        await held.close()
        try result.get()
    }

    public func state() async throws -> PlaybackState {
        if started, await !held.isOpen { throw TVError.connectionLost }
        let response = try await transport.send(request("GET", "/playback-info"))
        try Self.check(response, "playback-info")
        let info = (try? PropertyListSerialization.propertyList(from: response.body, format: nil)) as? [String: Any] ?? [:]
        func number(_ key: String) -> Double? { (info[key] as? NSNumber)?.doubleValue }
        let phase: PlaybackState.Phase = number("rate").map { $0 > 0 ? .playing : .paused } ?? .loading
        return PlaybackState(phase: phase, position: number("position"), duration: number("duration"))
    }

    private func control(_ path: String) async throws {
        try Self.check(await transport.send(request("POST", path)), path)
    }

    private func request(_ method: String, _ path: String, headers: [String: String] = [:], body: Data = Data()) throws -> HTTPRequest {
        guard let url = URL(string: base + path) else { throw TVError.badAddress }
        return HTTPRequest(method: method, url: url, headers: headers.merging(["User-Agent": "MediaControl/1.0"]) { a, _ in a }, body: body)
    }

    private static func check(_ response: HTTPResponse, _ what: String) throws {
        guard (200..<300).contains(response.status) else {
            throw TVError.refused(status: response.status, detail: what)
        }
    }
}
