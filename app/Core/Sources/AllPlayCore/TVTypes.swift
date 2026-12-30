import Foundation

public enum TVProtocol: String, Codable, Sendable { case dlna, lebo }

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data
    /// How many seconds to wait for an answer, when it isn't the usual few.
    public var timeout: Double?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data = Data(), timeout: Double? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ r: HTTPRequest) async throws -> HTTPResponse
}

/// What the TV says it is doing. Times are in seconds, and nil when the TV doesn't say.
public struct PlaybackState: Equatable, Sendable {
    public enum Phase: String, Sendable { case loading, playing, paused, stopped, unknown }
    public var phase: Phase
    public var position: Double?
    public var duration: Double?

    public init(phase: Phase, position: Double?, duration: Double?) {
        self.phase = phase
        self.position = position
        self.duration = duration
    }
}

public struct CastMedia: Sendable {
    public var url: URL
    public var title: String
    public var mime: String
    public var duration: Double?

    public init(url: URL, title: String, mime: String, duration: Double? = nil) {
        self.url = url
        self.title = title
        self.mime = mime
        self.duration = duration
    }
}

/// Some TVs open the video before they answer a play command, which takes a while when it is far away.
let playTimeout = 20.0

/// A TV that can be told what to play. Each casting protocol is one implementation.
public protocol TVController: Sendable {
    var proto: TVProtocol { get }
    func play(_ m: CastMedia) async throws
    func pause() async throws
    func resume() async throws
    func seek(to seconds: Double) async throws
    func stop() async throws
    func state() async throws -> PlaybackState
}

public enum TVError: Error, Equatable {
    case refused(status: Int, detail: String)
    case notARenderer
    case connectionLost
    case badAddress
}
