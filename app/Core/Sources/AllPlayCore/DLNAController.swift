import Foundation

public final class DLNAController: TVController {
    public let proto = TVProtocol.dlna
    private let description: DLNADescription
    private let transport: HTTPTransport

    public init(description: DLNADescription, transport: HTTPTransport) {
        self.description = description
        self.transport = transport
    }

    public func play(_ m: CastMedia) async throws {
        let url = XMLTree.escape(m.url.absoluteString)
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" \
        xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1">\
        <dc:title>\(XMLTree.escape(m.title))</dc:title><upnp:class>object.item.videoItem</upnp:class>\
        <res protocolInfo="http-get:*:\(XMLTree.escape(m.mime)):*">\(url)</res></item></DIDL-Lite>
        """
        do {
            try await call("SetAVTransportURI", "<CurrentURI>\(url)</CurrentURI><CurrentURIMetaData>\(XMLTree.escape(didl))</CurrentURIMetaData>", timeout: playTimeout)
        } catch let error as URLError where error.code == .timedOut {
            // It may still be opening the video.
        }
        try await call("Play", "<Speed>1</Speed>", timeout: playTimeout)
    }

    public func pause() async throws { try await call("Pause") }
    public func resume() async throws { try await call("Play", "<Speed>1</Speed>") }
    public func stop() async throws { try await call("Stop") }

    public func seek(to seconds: Double) async throws {
        let s = Int(max(0, seconds))
        let target = String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        try await call("Seek", "<Unit>REL_TIME</Unit><Target>\(target)</Target>")
    }

    public func state() async throws -> PlaybackState {
        let info = try await call("GetTransportInfo")
        let place = try await call("GetPositionInfo")
        let phase: PlaybackState.Phase
        switch info?.first("CurrentTransportState")?.text {
        case "PLAYING": phase = .playing
        case "PAUSED_PLAYBACK": phase = .paused
        case "TRANSITIONING": phase = .loading
        case "STOPPED", "NO_MEDIA_PRESENT": phase = .stopped
        default: phase = .unknown
        }
        return PlaybackState(phase: phase,
                             position: Self.seconds(place?.first("RelTime")?.text),
                             duration: Self.seconds(place?.first("TrackDuration")?.text))
    }

    @discardableResult
    private func call(_ action: String, _ arguments: String = "", timeout: Double? = nil) async throws -> XMLTree? {
        let service = "urn:schemas-upnp-org:service:AVTransport:1"
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:\(action) xmlns:u="\(service)"><InstanceID>0</InstanceID>\(arguments)</u:\(action)></s:Body></s:Envelope>
        """
        let response = try await transport.send(HTTPRequest(
            method: "POST", url: description.avTransport,
            headers: ["Content-Type": "text/xml; charset=\"utf-8\"", "SOAPACTION": "\"\(service)#\(action)\""],
            body: Data(body.utf8), timeout: timeout))
        let tree = try? XMLTree.parse(response.body)
        guard (200..<300).contains(response.status) else {
            let detail = [tree?.first("errorCode")?.text, tree?.first("errorDescription")?.text].compactMap { $0 }.joined(separator: " ")
            throw TVError.refused(status: response.status, detail: detail.isEmpty ? action : "\(action): \(detail)")
        }
        return tree
    }

    /// "H:MM:SS", perhaps with a fraction. Nil for anything else, such as NOT_IMPLEMENTED.
    private static func seconds(_ text: String?) -> Double? {
        let parts = (text ?? "").split(separator: ":").map { Double($0) }
        guard parts.count == 3, let h = parts[0], let m = parts[1], let s = parts[2] else { return nil }
        return h * 3600 + m * 60 + s
    }
}
