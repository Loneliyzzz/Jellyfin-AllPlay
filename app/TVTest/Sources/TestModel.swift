import AllPlayCore
import SwiftUI

@MainActor
final class TestModel: ObservableObject {
    enum Activity: Equatable { case idle, testing, lockTest(TVProtocol) }

    @AppStorage("address") var address = ""
    @AppStorage("link") var link = ""
    @Published private(set) var activity = Activity.idle
    @Published private(set) var message: String?
    @Published private(set) var results: [TVProtocol: [StepResult]] = [:]
    /// The step being asked about: "Did you see it on the TV?"
    @Published private(set) var question: String?

    private var answer: CheckedContinuation<Bool?, Never>?
    private var log: [String] = []
    private var item: ServerItem?
    private var controllers: [TVProtocol: TVController] = [:]
    private let transport = URLSessionTransport()
    private let audio = SilentAudio()

    var report: String {
        let device = "\(UIDevice.current.model), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        return reportText(finder: [device] + log, results: results, hiding: item)
    }

    /// The protocols the lock test can be run with, and what it would play.
    var lockTests: [(proto: TVProtocol, media: CastMedia)] {
        [TVProtocol.dlna, .lebo].compactMap { proto in
            guard controllers[proto] != nil, let media = soakMedia(after: results[proto] ?? [], item: item) else { return nil }
            return (proto, media)
        }
    }

    func runTest(txt: [String: String]) async {
        let typed: TVAddress
        do { typed = try TVAddress.parse(address) } catch { message = "Enter the TV's IP, such as 192.168.1.20."; return }
        item = nil
        if !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do { item = try ServerItem.parse(link) } catch {
                message = "That isn't a Jellyfin video page. Open a video in Safari and copy the whole address."
                return
            }
        }

        activity = .testing
        results = [:]
        controllers = [:]
        message = "Looking for the TV…"
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            activity = .idle
            UIApplication.shared.isIdleTimerDisabled = false
        }

        let found = await TVFinder(transport: transport).probe(typed, txt: txt)
        log = found.log
        guard !found.endpoints.isEmpty else {
            message = "The TV didn't answer. Scan its QR code, check that Tailscale is off, and try again."
            return
        }
        for endpoint in found.endpoints {
            let controller: TVController
            switch endpoint {
            case .dlna(let description): controller = DLNAController(description: description, transport: transport)
            case .lebo(let host, let port): controller = LeboController(host: host, port: port, held: NWHeldConnection(), transport: transport)
            }
            controllers[controller.proto] = controller
            message = "Testing \(controller.proto.title)…"
            let run = makeRun(controller)
            let add = { (step: StepResult) in self.results[controller.proto, default: []].append(step) }
            _ = await run.basics(onStep: add)
            if let item { _ = await run.server(item, onStep: add) }
        }
        message = "Done. Copy the report, or run the lock test first."
    }

    func runLockTest(_ proto: TVProtocol, _ media: CastMedia) async {
        guard let controller = controllers[proto] else { return }
        activity = .lockTest(proto)
        message = "Lock your iPhone now, and leave it for 10 minutes."
        defer {
            audio.stop()
            activity = .idle
        }
        do {
            try audio.start { [weak self] in self?.log.append("Lock test: \($0)") }
        } catch {
            log.append("Lock test: no background audio: \(error.localizedDescription)")
        }
        let result = await makeRun(controller).soak(media, minutes: 10)
        results[proto, default: []].append(result)
        message = "Lock test \(result.outcome.rawValue): \(result.detail)"
    }

    func reply(_ seen: Bool?) {
        question = nil
        answer?.resume(returning: seen)
        answer = nil
    }

    private func makeRun(_ controller: TVController) -> TestRun {
        TestRun(controller: controller, clock: ContinuousClock()) { [weak self] step in await self?.ask(step) ?? nil }
    }

    private func ask(_ step: String) async -> Bool? {
        question = step
        // Nobody may be looking; the test goes on without an answer.
        let giveUp = Task { [weak self] in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            self?.reply(nil)
        }
        defer { giveUp.cancel() }
        return await withCheckedContinuation { answer = $0 }
    }
}

extension TVProtocol {
    var title: String { self == .dlna ? "DLNA" : "LeBo" }
}
