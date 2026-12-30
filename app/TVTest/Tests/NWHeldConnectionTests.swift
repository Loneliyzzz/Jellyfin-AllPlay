import AllPlayCore
import Network
import XCTest
@testable import AllPlayTest

/// A tiny server that counts connections and answers each request.
private final class Server: @unchecked Sendable {
    private let queue = DispatchQueue(label: "server")
    private let listener = try! NWListener(using: .tcp, on: .any)
    private var connections: [NWConnection] = []
    var accepted: Int { queue.sync { connections.count } }

    func start(reply: String) async -> Int {
        await withCheckedContinuation { ready in
            listener.newConnectionHandler = { [self] c in
                connections.append(c)
                c.start(queue: queue)
                answer(c, reply)
            }
            listener.stateUpdateHandler = { [self] in
                if case .ready = $0 { ready.resume(returning: Int(listener.port!.rawValue)) }
            }
            listener.start(queue: queue)
        }
    }

    private func answer(_ c: NWConnection, _ reply: String) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, _, _ in
            guard data != nil else { return }
            c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in })
            answer(c, reply)
        }
    }

    func hangUp() { queue.sync { connections.forEach { $0.cancel() } } }
}

final class NWHeldConnectionTests: XCTestCase {
    private func request(_ port: Int) -> HTTPRequest {
        HTTPRequest(method: "POST", url: URL(string: "http://127.0.0.1:\(port)/play?a=1")!, body: Data("x".utf8))
    }

    func testHeldConnectionSurvivesTwoRequestsAndSeesClose() async throws {
        let server = Server()
        let port = await server.start(reply: "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nhi")
        let held = NWHeldConnection()
        for _ in 1...2 {
            let response = try await held.send(request(port))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(String(decoding: response.body, as: UTF8.self), "hi")
        }
        XCTAssertEqual(server.accepted, 1)
        var open = await held.isOpen
        XCTAssertTrue(open)

        server.hangUp()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        open = await held.isOpen
        XCTAssertFalse(open)
    }

    func testReplyWithoutLengthHasNoBody() async throws {
        let server = Server()
        let port = await server.start(reply: "HTTP/1.1 403 Forbidden\r\n\r\n")
        let response = try await NWHeldConnection().send(request(port))
        XCTAssertEqual(response.status, 403)
    }

    func testNobodyListeningFails() async {
        do {
            _ = try await NWHeldConnection(timeout: 2).send(request(9))
            XCTFail("should have thrown")
        } catch {}
    }

    func testCanBeUsedAgainAfterClosing() async throws {
        let server = Server()
        let port = await server.start(reply: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let held = NWHeldConnection()
        _ = try await held.send(request(port))
        await held.close()
        let open = await held.isOpen
        XCTAssertFalse(open)
        _ = try await held.send(request(port))
        XCTAssertEqual(server.accepted, 2)
    }
}
