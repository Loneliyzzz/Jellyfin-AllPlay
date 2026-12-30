import AllPlayCore
import SwiftUI

@MainActor
final class TestModel: ObservableObject {
    enum Activity: Equatable { case idle, testing, lockTest(TVProtocol) }

    @AppStorage("address") var address = ""
    @AppStorage("link") var link = ""
    /// Kept in case the app is closed during the lock test.
    @AppStorage("lastReport") private(set) var report = ""
    @Published private(set) var activity = Activity.idle
    @Published private(set) var message: String?
    @Published private(set) var results: [TVProtocol: [StepResult]] = [:]
    /// What the person is asked about the TV's screen.
    @Published private(set) var question: String?

    private var answer: CheckedContinuation<Bool?, Never>?
    private var log: [String] = []
    private var item: ServerItem?
    private var controllers: [TVProtocol: TVController] = [:]
    private let transport = URLSessionTransport()
    private let audio = SilentAudio()

    private func saveReport() {
        let device = "\(UIDevice.current.model), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        report = reportText(finder: [device] + log, results: results, hiding: item)
    }

    /// The protocols the lock test can be run with, and what it would play.
    var lockTests: [(proto: TVProtocol, media: CastMedia)] {
        [TVProtocol.dlna, .lebo].compactMap { proto in
            guard controllers[proto] != nil, let media = soakMedia(after: results[proto] ?? [], item: item) else { return nil }
            return (proto, media)
        }
    }

    func runTest(txt: [String: String], ports: [Int]) async {
        let typed: TVAddress
        do { typed = try TVAddress.parse(address) } catch { message = "Enter the TV's IP, such as 192.168.1.20."; return }
        var pasted: ServerItem?
        if !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do { pasted = try ServerItem.parse(link) } catch {
                message = "That isn't a Jellyfin video page. Open a video in Safari and copy the whole address."
                return
            }
        }

        activity = .testing
        item = pasted
        results = [:]
        controllers = [:]
        message = "Looking for the TV…"
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            activity = .idle
            UIApplication.shared.isIdleTimerDisabled = false
        }

        let found = await TVFinder(transport: transport).probe(typed, txt: txt, ports: ports)
        log = found.log
        saveReport()
        guard !found.endpoints.isEmpty else {
            message = "The TV didn't answer. Scan its QR code, turn any VPN off, check that Local Network is on for AllPlay Test in Settings, and try again."
            return
        }
        for endpoint in found.endpoints {
            let controller: TVController
            switch endpoint {
            case .dlna(let description): controller = DLNAController(description: description, transport: transport)
            case .lebo(let host, let port):
                // Only one of the ports that answered is likely to be the right one.
                if let earlier = results[.lebo] {
                    if earlier.contains(where: { $0.outcome == .passed }) { continue }
                    log.append("LeBo: nothing played, trying port \(port)")
                    results[.lebo] = nil
                }
                controller = LeboController(host: host, port: port, held: NWHeldConnection(), transport: transport)
            }
            controllers[controller.proto] = controller
            message = "Testing \(controller.proto.title)…"
            let run = makeRun(controller)
            let add: TestRun.OnStep = { step in
                self.results[controller.proto, default: []].append(step)
                self.saveReport()
            }
            _ = await run.basics(onStep: add)
            if let item { _ = await run.server(item, onStep: add) }
        }
        message = "Done. Copy the report, or run the lock test first."
    }

    func runLockTest(_ proto: TVProtocol, _ media: CastMedia) async {
        guard let controller = controllers[proto] else { return }
        activity = .lockTest(proto)
        message = "Starting the video. Don't lock your iPhone yet…"
        defer {
            audio.stop()
            activity = .idle
        }
        do {
            try audio.start { [weak self] in self?.log.append("Lock test: \($0)") }
        } catch {
            log.append("Lock test: no background audio: \(error.localizedDescription)")
        }
        let result = await makeRun(controller).soak(media, minutes: 10) {
            self.message = "Lock your iPhone now, and leave it for 10 minutes."
        }
        results[proto, default: []].append(result)
        saveReport()
        message = "Lock test \(result.outcome.rawValue): \(result.detail)"
    }

    func reply(_ seen: Bool?) {
        question = nil
        answer?.resume(returning: seen)
        answer = nil
    }

    private func makeRun(_ controller: TVController) -> TestRun {
        let transport = self.transport
        return TestRun(controller: controller, clock: ContinuousClock(),
                       confirm: { [weak self] step in await self?.ask(step) ?? nil },
                       reach: { await linkProblem($0, transport: transport) })
    }

    private func ask(_ step: String) async -> Bool? {
        let afterLockTest = step.hasSuffix("?")
        question = afterLockTest ? step : "Did you see “\(step)” on the TV?"
        // Nobody may be looking; the test goes on without an answer. After the lock test the phone may lie locked for longer.
        let patience: UInt64 = afterLockTest ? 1800 : 60
        let giveUp = Task { [weak self] in
            try await Task.sleep(nanoseconds: patience * 1_000_000_000)
            self?.reply(nil)
        }
        defer { giveUp.cancel() }
        return await withCheckedContinuation { answer = $0 }
    }
}

extension TVProtocol {
    var title: String { self == .dlna ? "DLNA" : "LeBo" }
}
