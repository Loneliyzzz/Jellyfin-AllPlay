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
