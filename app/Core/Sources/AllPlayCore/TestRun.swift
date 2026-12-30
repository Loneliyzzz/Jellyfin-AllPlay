import Foundation

public let sampleMP4 = CastMedia(
    url: URL(string: "https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/1080/Big_Buck_Bunny_1080_10s_5MB.mp4")!,
    title: "AllPlay test", mime: "video/mp4", duration: 10)
public let sampleHLS = CastMedia(
    url: URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8")!,
    title: "AllPlay test", mime: "application/vnd.apple.mpegurl", duration: 1800)

public struct StepResult: Equatable, Sendable {
    public enum Outcome: String, Sendable { case passed, failed, skipped }
    public var name: String
    public var outcome: Outcome
    public var detail: String

    public init(name: String, outcome: Outcome, detail: String) {
        self.name = name
        self.outcome = outcome
        self.detail = detail
    }
}

/// Tries things on a TV and says how each went. The TV's own account of what it is doing can be wrong either way, so
/// what someone saw on the screen decides when there is an answer.
public final class TestRun: @unchecked Sendable {
    public typealias OnStep = @MainActor (StepResult) -> Void

    private let controller: TVController
    private let sleep: (Double) async -> Void
    private let elapsed: () -> Double
    private let confirm: (String) async -> Bool?
    private let reach: (URL) async -> String?

    /// - Parameters:
    ///   - confirm: Asks whether the named step was seen on the TV. Nil when nobody answered.
    ///   - reach: Why this device can't open a link itself, or nil if it can.
    public init<C: Clock>(controller: TVController, clock: C,
                          confirm: @escaping (String) async -> Bool? = { _ in nil },
                          reach: @escaping (URL) async -> String? = { _ in nil }) where C.Duration == Duration {
        self.controller = controller
        self.confirm = confirm
        self.reach = reach
        let start = clock.now
        sleep = { try? await clock.sleep(until: clock.now.advanced(by: .seconds($0)), tolerance: nil) }
        elapsed = {
            let passed = start.duration(to: clock.now).components
            return Double(passed.seconds) + Double(passed.attoseconds) / 1e18
        }
    }

    /// Plays both samples, then tries the controls on one that worked.
    public func basics(onStep: OnStep) async -> [StepResult] {
        var results: [StepResult] = []
        func add(_ r: StepResult) async { results.append(r); await onStep(r) }

        let mp4 = await playStep("play mp4", sampleMP4, wait: 20)
        await add(mp4)
        try? await controller.stop()
        let hls = await playStep("play hls", sampleHLS, wait: 20)
        await add(hls)

        let playing: CastMedia
        if hls.outcome == .passed {
            playing = sampleHLS
        } else if mp4.outcome == .passed, await start(sampleMP4, wait: 20).accepted {
            playing = sampleMP4
        } else {
            try? await controller.stop()
            for name in ["pause", "seek", "stop"] { await add(StepResult(name: name, outcome: .skipped, detail: "nothing was playing")) }
            return results
        }
        await add(await pauseStep())
        if let duration = playing.duration, duration > 60 {
            await add(await seekStep(to: min(300, duration / 2)))
        } else {
            await add(StepResult(name: "seek", outcome: .skipped, detail: "only the 10 second clip played, which is too short"))
        }
        await add(await attempt("stop") { try await self.controller.stop(); return (true, "accepted") })
        return results
    }

    /// Plays a video from the server in each format. A converted one takes the server a while to start.
    public func server(_ i: ServerItem, onStep: OnStep) async -> [StepResult] {
        var results: [StepResult] = []
        for format in ServerFormat.allCases {
            let media = serverMedia(i, format, session: UUID().uuidString)
            let result = await playStep("server \(format.rawValue)", media, wait: 45)
            try? await controller.stop()
            results.append(result)
            await onStep(result)
        }
        return results
    }

    /// Checks that the video keeps playing for as long as asked, with the phone locked.
    /// - Parameter onStart: Called once the video plays, which is when to lock the phone.
    public func soak(_ media: CastMedia, minutes: Int, onStart: @MainActor () -> Void) async -> StepResult {
        let name = "lock test"
        let started = await start(media, wait: 45)
        guard started.accepted else { return StepResult(name: name, outcome: .failed, detail: started.detail) }
        await onStart()

        let from = elapsed()
        var lastCheck = from, lastGood = from, lastSeenPlaying = from, longestGap = 0.0
        var lastPosition: Double?
        var everGood = false
        var problem: String?

        while true {
            await sleep(10)
            let now = elapsed()
            longestGap = max(longestGap, now - lastCheck)
            // iOS had suspended the app, so the TV hasn't been failing for all that time. It still has to be seen playing.
            if now - lastCheck > 30 { lastGood = now }
            lastCheck = now

            var good = false
            var lost = false
            do {
                let state = try await controller.state()
                if state.phase == .stopped {
                    problem = "the TV stopped playing"
                } else if let position = state.position {
                    good = lastPosition.map { position > $0 } ?? true
                    if !good { problem = "the video stood still" }
                    lastPosition = position
                } else {
                    good = state.phase == .playing && lastPosition == nil
                    if !good { problem = "the TV stopped saying that it plays" }
                }
            } catch {
                problem = describe(error)
                lost = error as? TVError == .connectionLost
            }
            if good {
                everGood = true
                lastGood = now
                lastSeenPlaying = now
            }
            let done = now - from >= Double(minutes) * 60
            if done, good {
                problem = nil
                break
            }
            if lost || (everGood && now - lastGood >= 60) || (done && !everGood) { break }
        }

        let gap = longestGap > 30 ? " (iOS paused the app for up to \(Int(longestGap)) s)" : ""
        let account: String
        if let problem {
            account = everGood ? "stopped after \(Int((lastSeenPlaying - from) / 60)) min: \(problem)" : "the TV gave no usable status: \(problem)"
        } else {
            account = "played for \(minutes) min"
        }
        let seen = await confirm("Is it still playing?")
        try? await controller.stop()
        switch seen {
        case true?: return StepResult(name: name, outcome: .passed, detail: account + gap + "; still seen playing afterwards")
        case false?: return StepResult(name: name, outcome: .failed, detail: account + gap + "; not seen playing afterwards")
        case nil where problem == nil: return StepResult(name: name, outcome: .passed, detail: account + gap + "; nobody confirmed it")
        case nil: return StepResult(name: name, outcome: .failed, detail: account + gap)
        }
    }

    private func playStep(_ name: String, _ media: CastMedia, wait: Double) async -> StepResult {
        let result = await start(media, wait: wait)
        let seen = result.accepted ? await confirm(name) : nil
        var detail = result.detail
        if result.accepted {
            detail += seen == nil ? "; nobody confirmed it" : seen == true ? "; seen on the TV" : "; not seen on the TV"
        }
        let worked = seen ?? result.playing
        if !worked, let problem = await reach(media.url) { detail += "; " + problem }
        return StepResult(name: name, outcome: worked ? .passed : .failed, detail: detail)
    }

    /// Plays, then waits until the position moves: TVs accept links they turn out not to be able to open.
    private func start(_ media: CastMedia, wait: Double) async -> (accepted: Bool, playing: Bool, detail: String) {
        var problem = "accepted, but playback didn't start"
        do {
            try await controller.play(media)
        } catch let error as URLError where error.code == .timedOut {
            problem = "no answer in time, and playback didn't seem to start"
        } catch {
            return (false, false, describe(error))
        }
        let from = elapsed()
        var first: Double?
        var withoutPosition = 0
        while elapsed() - from < wait {
            await sleep(1)
            do {
                let state = try await controller.state()
                if let position = state.position {
                    if let first, position > first { return (true, true, "started within \(Int((elapsed() - from).rounded(.up))) s") }
                    first = min(first ?? position, position)
                } else if state.phase == .playing {
                    withoutPosition += 1
                    if withoutPosition >= 5 { return (true, true, "playing, position unknown") }
                }
            } catch TVError.connectionLost {
                return (true, false, "accepted, then " + describe(TVError.connectionLost))
            } catch {
                problem = "accepted, but no status: \(describe(error))"
            }
        }
        return (true, false, problem)
    }

    private func pauseStep() async -> StepResult {
        await attempt("pause") {
            try await self.controller.pause()
            await self.sleep(2)
            let before = try? await self.controller.state()
            await self.sleep(3)
            let after = try? await self.controller.state()
            try? await self.controller.resume()
            if before?.phase == .paused { return (true, "paused") }
            guard let was = before?.position, let isNow = after?.position else { return (true, "accepted, but the TV doesn't say whether it paused") }
            return was == isNow ? (true, "paused") : (false, "accepted, but it kept playing")
        }
    }

    private func seekStep(to target: Double) async -> StepResult {
        await attempt("seek") {
            try await self.controller.seek(to: target)
            var last: Double?
            for _ in 1...10 {
                await self.sleep(1)
                last = (try? await self.controller.state())?.position ?? last
                if let last, abs(last - target) <= 10 { return (true, "landed at \(Int(last)) s") }
            }
            guard let last else { return (true, "accepted, position unknown") }
            return (false, "at \(Int(last)) s instead of \(Int(target)) s")
        }
    }

    private func attempt(_ name: String, _ work: () async throws -> (Bool, String)) async -> StepResult {
        do {
            let (worked, detail) = try await work()
            return StepResult(name: name, outcome: worked ? .passed : .failed, detail: detail)
        } catch {
            return StepResult(name: name, outcome: .failed, detail: describe(error))
        }
    }
}

func describe(_ error: Error) -> String {
    switch error {
    case TVError.refused(let status, let detail): return "the TV refused (HTTP \(status), \(detail))"
    case TVError.connectionLost: return "the TV closed the connection"
    case TVError.notARenderer: return "not a TV that can be cast to"
    case TVError.badAddress: return "the address isn't valid"
    default: return error.localizedDescription
    }
}

/// The results as text to send on, without anything that leads to the server.
public func reportText(finder: [String], results: [TVProtocol: [StepResult]], hiding item: ServerItem?) -> String {
    var lines = ["AllPlay TV test", "", "Finding the TV"] + finder.map { "  " + $0 }
    for proto in [TVProtocol.dlna, .lebo] {
        guard let steps = results[proto] else { continue }
        lines += ["", proto == .dlna ? "DLNA" : "LeBo"]
        lines += steps.map { "  [\($0.outcome.rawValue)] \($0.name): \($0.detail)" }
    }
    var text = lines.joined(separator: "\n")
    if let item {
        text = text.replacingOccurrences(of: item.itemID, with: "<video>", options: .caseInsensitive)
        if let host = item.base.host { text = text.replacingOccurrences(of: host, with: "<server>", options: .caseInsensitive) }
    }
    return text
}

/// The longest video that worked, for the lock test. Nil when only the ten second sample did.
public func soakMedia(after steps: [StepResult], item: ServerItem?) -> CastMedia? {
    func passed(_ name: String) -> Bool { steps.contains { $0.name == name && $0.outcome == .passed } }
    if let item {
        // Converted ones first: they are what casting will mostly use.
        for format in [ServerFormat.mp4, .ts, .original] where passed("server \(format.rawValue)") {
            return serverMedia(item, format, session: UUID().uuidString)
        }
    }
    return passed("play hls") ? sampleHLS : nil
}
