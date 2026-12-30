import Foundation
import Testing
@testable import AllPlayCore

private let media = CastMedia(url: URL(string: "https://jellyfin.example/v?a=1&b=2")!, title: "Film", mime: "video/mp4")

private func make(_ held: FakeHeldConnection, _ transport: FakeTransport = FakeTransport()) -> LeboController {
    LeboController(host: "192.0.2.5", port: 52266, held: held, transport: transport)
}

private func info(_ entries: String) -> FakeTransport {
    FakeTransport { _ in ok("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>\(entries)</dict></plist>") }
}

@Suite struct LeboControllerTests {
    @Test func playUsesHeldConnection() async throws {
        let held = FakeHeldConnection(), transport = FakeTransport()
        try await make(held, transport).play(media)
        let sent = await held.requests
        #expect(transport.requests.isEmpty)
        #expect(sent.count == 1)
        #expect(sent[0].method == "POST")
        #expect(sent[0].url.absoluteString == "http://192.0.2.5:52266/play")
        #expect(sent[0].headers["Content-Type"] == "text/parameters")
        #expect(sent[0].headers["User-Agent"] == "MediaControl/1.0")
        #expect(sent[0].text == "Content-Location: https://jellyfin.example/v?a=1&b=2\nStart-Position: 0.0\n")
    }

    @Test func connectionStaysOpenAfterPlay() async throws {
        let held = FakeHeldConnection()
        try await make(held).play(media)
        #expect(await held.isOpen)
    }

    @Test func controlsUseSeparateConnections() async throws {
        let held = FakeHeldConnection(), transport = FakeTransport()
        let c = make(held, transport)
        try await c.play(media)
        try await c.pause(); try await c.resume(); try await c.seek(to: 90); try await c.stop()
        #expect(transport.requests.map { "\($0.method) \($0.url.absoluteString)" } == [
            "POST http://192.0.2.5:52266/rate?value=0",
            "POST http://192.0.2.5:52266/rate?value=1",
            "POST http://192.0.2.5:52266/scrub?position=90.0",
            "POST http://192.0.2.5:52266/stop",
        ])
        #expect(await held.requests.count == 1)
        #expect(await !held.isOpen)
    }

    @Test func stopClosesEvenWhenTheTVFailsToAnswer() async throws {
        let held = FakeHeldConnection()
        let c = make(held, FakeTransport { _ in throw URLError(.timedOut) })
        try await c.play(media)
        await #expect(throws: (any Error).self) { try await c.stop() }
        #expect(await !held.isOpen)
    }

    @Test func stateReadsPlist() async throws {
        let playing = "<key>position</key><real>12.5</real><key>duration</key><integer>100</integer><key>rate</key>"
        #expect(try await make(FakeHeldConnection(), info(playing + "<real>1</real>")).state()
            == PlaybackState(phase: .playing, position: 12.5, duration: 100))
        #expect(try await make(FakeHeldConnection(), info(playing + "<real>0</real>")).state().phase == .paused)
        #expect(try await make(FakeHeldConnection(), info("")).state()
            == PlaybackState(phase: .loading, position: nil, duration: nil))
    }

    @Test func closedConnectionIsLost() async throws {
        let held = FakeHeldConnection()
        let c = make(held, info(""))
        try await c.play(media)
        await held.close()
        await #expect(throws: TVError.connectionLost) { try await c.state() }
    }

    @Test func nonSuccessPlayIsRefused() async throws {
        do {
            try await make(FakeHeldConnection(status: 403)).play(media)
            Issue.record("play should have thrown")
        } catch TVError.refused(let status, _) {
            #expect(status == 403)
        }
    }
}
