import Foundation
import Testing
@testable import AllPlayCore

private let tv = DLNADescription(name: "Room TV", avTransport: URL(string: "http://192.0.2.5:49152/avt")!)
private let media = CastMedia(url: URL(string: "https://jellyfin.example/v?a=1&b=2")!, title: "Tom & <Jerry>", mime: "video/mp4", duration: nil)

private func reply(_ inner: String) -> String {
    "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:R xmlns:u=\"x\">\(inner)</u:R></s:Body></s:Envelope>"
}

private func controller(transport state: String, position: String) -> DLNAController {
    DLNAController(description: tv, transport: FakeTransport { r in
        r.headers["SOAPACTION"]!.contains("GetTransportInfo")
            ? ok(reply("<CurrentTransportState>\(state)</CurrentTransportState>"))
            : ok(reply(position))
    })
}

@Suite struct DLNAControllerTests {
    @Test func playSendsSetURIThenPlay() async throws {
        let t = FakeTransport()
        try await DLNAController(description: tv, transport: t).play(media)
        #expect(t.requests.map { $0.headers["SOAPACTION"] } == [
            "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
            "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"",
        ])
        #expect(t.requests.allSatisfy { $0.method == "POST" && $0.url == tv.avTransport && $0.text.contains("<InstanceID>0</InstanceID>") })
    }

    @Test func ampersandSurvives() async throws {
        let t = FakeTransport()
        try await DLNAController(description: tv, transport: t).play(media)
        let soap = try XMLTree.parse(t.requests[0].body)
        #expect(soap.first("CurrentURI")?.text == media.url.absoluteString)
        let didl = try XMLTree.parse(Data(try #require(soap.first("CurrentURIMetaData")).text.utf8))
        #expect(didl.first("res")?.text == media.url.absoluteString)
        #expect(didl.first("title")?.text == "Tom & <Jerry>")
    }

    @Test func didlCarriesMime() async throws {
        let t = FakeTransport()
        try await DLNAController(description: tv, transport: t).play(media)
        let soap = try XMLTree.parse(t.requests[0].body)
        let didl = try XMLTree.parse(Data(try #require(soap.first("CurrentURIMetaData")).text.utf8))
        #expect(didl.first("res")?.attributes["protocolInfo"] == "http-get:*:video/mp4:*")
    }

    @Test func seekFormatsTime() async throws {
        let t = FakeTransport()
        try await DLNAController(description: tv, transport: t).seek(to: 3725)
        let soap = try XMLTree.parse(t.requests[0].body)
        #expect(soap.first("Unit")?.text == "REL_TIME")
        #expect(soap.first("Target")?.text == "01:02:05")
    }

    @Test func pauseResumeStop() async throws {
        let t = FakeTransport()
        let c = DLNAController(description: tv, transport: t)
        try await c.pause(); try await c.resume(); try await c.stop()
        #expect(t.requests.map { $0.headers["SOAPACTION"]!.split(separator: "#").last! } == ["Pause\"", "Play\"", "Stop\""])
    }

    @Test func stateReadsPosition() async throws {
        let c = controller(transport: "PLAYING", position: "<TrackDuration>0:23:40</TrackDuration><RelTime>0:12:31</RelTime>")
        #expect(try await c.state() == PlaybackState(phase: .playing, position: 751, duration: 1420))
    }

    @Test(arguments: [
        "<TrackDuration>NOT_IMPLEMENTED</TrackDuration><RelTime>NOT_IMPLEMENTED</RelTime>",
        "<TrackDuration></TrackDuration><RelTime></RelTime>",
        "",
    ])
    func missingTimesAreNil(position: String) async throws {
        let c = controller(transport: "PLAYING", position: position)
        #expect(try await c.state() == PlaybackState(phase: .playing, position: nil, duration: nil))
    }

    @Test(arguments: [("TRANSITIONING", PlaybackState.Phase.loading), ("PAUSED_PLAYBACK", .paused), ("STOPPED", .stopped),
                      ("NO_MEDIA_PRESENT", .stopped), ("VENDOR_THING", .unknown)])
    func mapsStates(raw: String, phase: PlaybackState.Phase) async throws {
        #expect(try await controller(transport: raw, position: "").state().phase == phase)
    }

    @Test func soapFaultIsRefused() async throws {
        let c = DLNAController(description: tv, transport: FakeTransport { _ in
            HTTPResponse(status: 500, body: Data(reply("<errorCode>714</errorCode><errorDescription>Illegal MIME-type</errorDescription>").utf8))
        })
        do {
            try await c.play(media)
            Issue.record("play should have thrown")
        } catch TVError.refused(let status, let detail) {
            #expect(status == 500)
            #expect(detail.contains("714"))
        }
    }

    @Test func slowTVIsGivenTimeAndStillToldToPlay() async throws {
        let t = FakeTransport { r in
            if r.headers["SOAPACTION"]!.contains("SetAVTransportURI") { throw URLError(.timedOut) }
            return ok("")
        }
        try await DLNAController(description: tv, transport: t).play(media)
        #expect(t.requests.count == 2)
        #expect(t.requests.allSatisfy { $0.timeout == 20 })
    }
}
