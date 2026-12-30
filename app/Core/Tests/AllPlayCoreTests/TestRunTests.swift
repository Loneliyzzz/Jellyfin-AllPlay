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

@MainActor @Suite struct TestRunTests {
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
        #expect(first == StepResult(name: "play mp4", outcome: .failed, detail: "accepted, but playback didn't start; nobody confirmed it"))
    }

    @Test func unknownPositionIsNotAFailure() async {
        let (_, run) = setUp { $0.hidesPosition = true }
        let results = await run.basics { _ in }
        #expect(results[0] == StepResult(name: "play mp4", outcome: .passed, detail: "playing, position unknown; nobody confirmed it"))
        #expect(results.allSatisfy { $0.outcome == .passed }, "\(results)")
    }

    @Test func restSkippedWhenNothingPlays() async {
        let (_, run) = setUp { $0.refuses = { _ in true } }
        #expect(await run.basics { _ in }.map(\.outcome) == [.failed, .failed, .skipped, .skipped, .skipped])
    }

    @Test func controlsUseTheSampleThatPlays() async {
        let (tv, run) = setUp { $0.refuses = { $0.mime != "video/mp4" } }
        #expect(await run.basics { _ in }.map(\.outcome) == [.passed, .failed, .passed, .skipped, .passed])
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

    @Test func seenOnTheTVPassesWhateverTheStatusSays() async {
        for change in [{ $0.frozen = true }, { $0.stateFails = true }, { $0.losesConnectionAfter = 0 }, { $0.playTimesOut = true; $0.stateFails = true }] as [(FakeTV) -> Void] {
            let (_, run) = setUp(seen: true, change)
            let results = await run.basics { _ in }
            #expect(results[0].outcome == .passed, "\(results)")
            #expect(results[0].detail.contains("seen on the TV"))
            #expect(results[2].outcome != .skipped)
        }
    }

    @Test func refusedPlayIsNotAskedAbout() async {
        let clock = InstantClock(), tv = FakeTV(InstantClock())
        tv.refuses = { _ in true }
        let run = TestRun(controller: tv, clock: clock, confirm: { _ in Issue.record("asked"); return true })
        #expect(await run.basics { _ in }[0].outcome == .failed)
    }

    @Test func slowStatusDoesNotStretchTheWait() async {
        let clock = InstantClock(), tv = FakeTV(clock)
        tv.frozen = true
        tv.stateTakes = 5
        _ = await TestRun(controller: tv, clock: clock).server(item) { _ in }
        #expect(clock.seconds < 3 * 60)
    }

    @Test func serverProblemIsNamed() async {
        let clock = InstantClock(), tv = FakeTV(clock)
        tv.frozen = true
        let run = TestRun(controller: tv, clock: clock, reach: { _ in "this iPhone got HTTP 404" })
        #expect(await run.server(item) { _ in }[0].detail.contains("this iPhone got HTTP 404"))
    }

    @Test func serverTriesEachFormat() async {
        let (tv, run) = setUp { $0.refuses = { $0.url.path.hasSuffix(".ts") } }
        let results = await run.server(item) { _ in }
        #expect(results.map(\.name) == ["server original", "server mp4", "server ts"])
        #expect(results.map(\.outcome) == [.passed, .passed, .failed])
        #expect(tv.calls.filter { $0 == "stop" }.count == 3)
    }

    private func soak(seen: Bool? = nil, _ change: (FakeTV) -> Void = { _ in }) async -> StepResult {
        let (tv, run) = setUp(seen: seen, change)
        let result = await run.soak(sampleHLS, minutes: 10) {}
        if result.outcome == .passed { #expect(tv.clock.seconds >= 600) }
        return result
    }

    @Test func soakPasses() async {
        #expect(await soak().outcome == .passed)
        #expect(await soak { $0.hidesPosition = true }.outcome == .passed)
    }

    @Test func soakReportsWhenLost() async {
        let result = await soak { $0.losesConnectionAfter = 245 }
        #expect(result == StepResult(name: "lock test", outcome: .failed, detail: "stopped after 4 min: the TV closed the connection"))
    }

    @Test(arguments: [true, false]) func soakFailsWhenTheTVStops(quietly: Bool) async {
        let result = await soak { $0.stopsAfter = 100; $0.goesQuiet = quietly }
        #expect(result.outcome == .failed, "\(result)")
    }

    @Test func soakFailsWhenTheTVStoppedWhileTheAppWasSuspended() async {
        let result = await soak { $0.stopsAfter = 100; $0.clock.suspension = (after: 60, until: 800) }
        #expect(result.outcome == .failed, "\(result)")
        #expect(result.detail.contains("iOS paused the app"))
    }

    @Test func soakPassesAfterASuspensionTheTVSatThrough() async {
        #expect(await soak { $0.clock.suspension = (after: 60, until: 800) }.outcome == .passed)
    }

    @Test func soakAsksWhenTheTVGivesNoStatus() async {
        #expect(await soak(seen: true) { $0.stateFails = true }.outcome == .passed)
        #expect(await soak(seen: false) { $0.stateFails = true }.outcome == .failed)
        #expect(await soak(seen: nil) { $0.stateFails = true }.outcome == .failed)
        #expect(await soak(seen: false).outcome == .failed)
    }

    @Test func soakSaysWhenToLock() async {
        var told = 0
        let (_, run) = setUp()
        _ = await run.soak(sampleHLS, minutes: 1) { told += 1 }
        #expect(told == 1)
        let (_, refused) = setUp { $0.refuses = { _ in true } }
        _ = await refused.soak(sampleHLS, minutes: 1) { told += 1 }
        #expect(told == 1)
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
