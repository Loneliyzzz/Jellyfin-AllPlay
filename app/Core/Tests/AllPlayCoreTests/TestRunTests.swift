import Foundation
import Testing
@testable import AllPlayCore

private let item = ServerItem(base: URL(string: "https://jellyfin.example")!, itemID: "0123456789abcdef0123456789abcdef")

private func setUp(seen: Bool? = nil, _ change: (FakeTV) -> Void = { _ in }) -> (FakeTV, TestRun) {
    let clock = InstantClock()
    let tv = FakeTV(clock)
    change(tv)
    return (tv, TestRun(controller: tv, clock: clock, confirm: { _ in seen }))
}

@Suite struct TestRunTests {
    @Test func basicsOrder() async {
        let (tv, run) = setUp()
        var live: [StepResult] = []
        let results = await run.basics { live.append($0) }
        #expect(results.map(\.name) == ["play mp4", "play hls", "pause", "seek", "stop"])
        #expect(results.allSatisfy { $0.outcome == .passed }, "\(results)")
        #expect(live == results)
        #expect(tv.calls.last == "stop")
    }

    @Test func playPassesOnlyWhenPositionAdvances() async {
        let (_, run) = setUp { $0.frozen = true }
        let first = await run.basics { _ in }[0]
        #expect(first == StepResult(name: "play mp4", outcome: .failed, detail: "accepted, but playback didn't start"))
    }

    @Test func unknownPositionIsNotAFailure() async {
        let (_, run) = setUp { $0.hidesPosition = true }
        let results = await run.basics { _ in }
        #expect(results[0] == StepResult(name: "play mp4", outcome: .passed, detail: "playing, position unknown"))
        #expect(results.allSatisfy { $0.outcome == .passed }, "\(results)")
    }

    @Test func restSkippedWhenNothingPlays() async {
        let (_, run) = setUp { $0.refuses = { _ in true } }
        #expect(await run.basics { _ in }.map(\.outcome) == [.failed, .failed, .skipped, .skipped, .skipped])
    }

    @Test func controlsUseTheSampleThatPlays() async {
        let (tv, run) = setUp { $0.refuses = { $0.mime != "video/mp4" } }
        #expect(await run.basics { _ in }.map(\.outcome) == [.passed, .failed, .passed, .passed, .passed])
        #expect(tv.calls.filter { $0.hasPrefix("play") }.last?.hasSuffix(".mp4") == true)
    }

    @Test func ignoredSeekFails() async {
        let (_, run) = setUp { $0.ignoresSeek = true }
        let seek = await run.basics { _ in }[3]
        #expect(seek.outcome == .failed)
        #expect(seek.detail.contains("instead of 300 s"))
    }

    @Test func notSeenOnTheTVFails() async {
        let (_, run) = setUp(seen: false)
        let first = await run.basics { _ in }[0]
        #expect(first.outcome == .failed)
        #expect(first.detail.contains("not seen on the TV"))
    }

    @Test func serverTriesEachFormat() async {
        let (tv, run) = setUp { $0.refuses = { $0.url.path.hasSuffix(".ts") } }
        let results = await run.server(item) { _ in }
        #expect(results.map(\.name) == ["server original", "server mp4", "server ts"])
        #expect(results.map(\.outcome) == [.passed, .passed, .failed])
        #expect(tv.calls.filter { $0 == "stop" }.count == 3)
    }

    @Test func soakPasses() async {
        let (tv, run) = setUp()
        let result = await run.soak(sampleHLS, minutes: 10)
        #expect(result.outcome == .passed, "\(result)")
        #expect(tv.clock.seconds >= 600)
    }

    @Test func soakReportsWhenLost() async {
        let (_, run) = setUp { $0.losesConnectionAfter = 245 }
        let result = await run.soak(sampleHLS, minutes: 10)
        #expect(result == StepResult(name: "lock test", outcome: .failed, detail: "stopped after 4 min: the TV closed the connection"))
    }

    @Test func reportHidesServer() async {
        let (_, run) = setUp { $0.refuses = { _ in true } }
        let results = await run.server(item) { _ in }
        #expect(results[0].detail.contains("jellyfin.example"))
        let text = reportText(finder: ["LeBo port 7000: no answer"], results: [.dlna: results], hiding: item)
        #expect(!text.contains("jellyfin.example"))
        #expect(!text.contains(item.itemID))
        #expect(text.contains("LeBo port 7000: no answer"))
        #expect(text.contains("[failed] server original: "))
    }
}
