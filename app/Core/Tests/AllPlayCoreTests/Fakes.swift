import Foundation
@testable import AllPlayCore

/// Records what was sent and answers through a closure.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [HTTPRequest] = []
    private let answer: @Sendable (HTTPRequest) throws -> HTTPResponse

    init(_ answer: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse = { _ in HTTPResponse(status: 200, body: Data()) }) {
        self.answer = answer
    }

    var requests: [HTTPRequest] { lock.withLock { sent } }

    func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        lock.withLock { sent.append(r) }
        return try answer(r)
    }
}

extension HTTPRequest {
    var text: String { String(decoding: body, as: UTF8.self) }
}

func ok(_ text: String) -> HTTPResponse { HTTPResponse(status: 200, body: Data(text.utf8)) }

/// Stands in for the one connection LeBo TVs need kept open.
actor FakeHeldConnection: HeldConnection {
    private(set) var requests: [HTTPRequest] = []
    private(set) var isOpen = false
    private let status: Int

    init(status: Int = 200) { self.status = status }

    func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        requests.append(r)
        isOpen = true
        return HTTPResponse(status: status, body: Data())
    }

    func close() async { isOpen = false }
}

/// A clock on which waiting takes no time.
final class InstantClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by d: Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let lock = NSLock()
    private var time = Instant(offset: .zero)
    var now: Instant { lock.withLock { time } }
    var minimumResolution: Duration { .zero }
    var seconds: Double { Double(now.offset.components.seconds) }

    /// Makes the first wait after this many seconds last until the second number, as when iOS suspends the app.
    var suspension: (after: Double, until: Double)?

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        lock.withLock {
            time = max(time, deadline)
            if let s = suspension, time.offset >= .seconds(s.after) {
                time = Instant(offset: .seconds(s.until))
                suspension = nil
            }
        }
        await Task.yield()
    }
}

/// A TV that plays along with the clock, with ways to misbehave.
final class FakeTV: TVController, @unchecked Sendable {
    let proto = TVProtocol.dlna
    let clock: InstantClock
    var calls: [String] = []
    var refuses: (CastMedia) -> Bool = { _ in false }
    var frozen = false
    var hidesPosition = false
    var ignoresSeek = false
    var losesConnectionAfter: Double?
    var stopsAfter: Double?
    var stateFails = false
    var stateTakes = 0.0
    var playTimesOut = false
    /// Whether a TV that stopped says nothing useful, as LeBo ones do, rather than that it stopped.
    var goesQuiet = false
    private var phase = PlaybackState.Phase.stopped
    private var from = 0.0, at = 0.0

    init(_ clock: InstantClock) { self.clock = clock }

    private var position: Double { frozen ? 0 : phase == .playing ? from + clock.seconds - at : from }
    private func set(_ p: PlaybackState.Phase, _ position: Double) { phase = p; from = position; at = clock.seconds }

    func play(_ m: CastMedia) async throws {
        calls.append("play \(m.url.absoluteString)")
        if refuses(m) { throw TVError.refused(status: 500, detail: "716 not found: \(m.url.absoluteString)") }
        set(.playing, 0)
        if playTimesOut { throw URLError(.timedOut) }
    }
    func pause() async throws { calls.append("pause"); set(.paused, position) }
    func resume() async throws { calls.append("resume"); set(.playing, position) }
    func seek(to s: Double) async throws { calls.append("seek"); if !ignoresSeek { set(phase, s) } }
    func stop() async throws { calls.append("stop"); set(.stopped, 0) }
    func state() async throws -> PlaybackState {
        if stateTakes > 0 { try await clock.sleep(for: .seconds(stateTakes)) }
        if let limit = losesConnectionAfter, clock.seconds >= limit { throw TVError.connectionLost }
        if stateFails { throw TVError.refused(status: 501, detail: "GetPositionInfo") }
        if let limit = stopsAfter, clock.seconds >= limit {
            return PlaybackState(phase: goesQuiet ? .loading : .stopped, position: nil, duration: nil)
        }
        return PlaybackState(phase: phase, position: hidesPosition ? nil : position, duration: hidesPosition ? nil : 1800)
    }
}
