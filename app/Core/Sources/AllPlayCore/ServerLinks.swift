import Foundation

/// A video on a Jellyfin server, taken from the address of its page in the browser.
public struct ServerItem: Equatable, Sendable {
    public var base: URL
    public var itemID: String

    public init(base: URL, itemID: String) {
        self.base = base
        self.itemID = itemID
    }

    public static func parse(_ pasted: String) throws -> ServerItem {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("http://") || text.hasPrefix("https://"),
              let web = text.range(of: "/web/"),
              let base = URL(string: String(text[..<web.lowerBound])), base.host != nil,
              let found = text.range(of: "[?&]id=[0-9a-fA-F]{32}(?![0-9a-fA-F])", options: .regularExpression) else { throw TVError.badAddress }
        return ServerItem(base: base, itemID: String(text[found].suffix(32)))
    }
}

/// Why this device can't open a link, or nil if it can. Tells a wrong link or a server that is down from a TV that can't
/// reach it.
public func linkProblem(_ url: URL, transport: HTTPTransport) async -> String? {
    do {
        let status = try await transport.send(HTTPRequest(method: "HEAD", url: url, timeout: 10)).status
        return (200..<400).contains(status) ? nil : "this iPhone got HTTP \(status)"
    } catch {
        return "this iPhone couldn't reach it either"
    }
}

/// The ways to ask the server for the video: as it is, or converted.
public enum ServerFormat: String, CaseIterable, Sendable { case original, mp4, ts }

public func serverMedia(_ i: ServerItem, _ f: ServerFormat, session: String) -> CastMedia {
    var parts = URLComponents(url: i.base, resolvingAgainstBaseURL: false)!
    parts.path += "/Videos/\(i.itemID)/stream" + (f == .original ? "" : ".\(f.rawValue)")
    parts.queryItems = f == .original ? [URLQueryItem(name: "static", value: "true")] : [
        URLQueryItem(name: "videoCodec", value: "h264"),
        URLQueryItem(name: "audioCodec", value: "aac"),
        URLQueryItem(name: "maxAudioChannels", value: "2"),
        URLQueryItem(name: "maxHeight", value: "1080"),
        URLQueryItem(name: "videoBitRate", value: "8000000"),
        URLQueryItem(name: "deviceId", value: "allplay-test"),
        URLQueryItem(name: "playSessionId", value: session),
    ]
    return CastMedia(url: parts.url!, title: "AllPlay test", mime: f == .ts ? "video/mpeg" : "video/mp4")
}
