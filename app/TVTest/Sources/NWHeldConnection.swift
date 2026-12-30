import AllPlayCore
import Foundation
import Network

/// A TCP connection that stays open between requests and notices when the TV closes it.
final class NWHeldConnection: HeldConnection, @unchecked Sendable {
    // Everything below is only touched on this queue.
    private let queue = DispatchQueue(label: "allplay.held")
    private let timeout: Double
    private var connection: NWConnection?
    private var buffer = Data()
    private var waiting: CheckedContinuation<HTTPResponse, Error>?
    private var requestNumber = 0

    init(timeout: Double = 10) { self.timeout = timeout }

    var isOpen: Bool {
        get async { await withCheckedContinuation { c in queue.async { c.resume(returning: self.connection != nil) } } }
    }

    func close() async {
        await withCheckedContinuation { c in
            queue.async {
                self.end(TVError.connectionLost)
                c.resume()
            }
        }
    }

    func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        guard let host = r.url.host, let port = NWEndpoint.Port(rawValue: UInt16(r.url.port ?? 80)) else { throw TVError.badAddress }
        return try await withCheckedThrowingContinuation { done in
            queue.async {
                guard self.waiting == nil else { return done.resume(throwing: URLError(.cannotLoadFromNetwork)) }
                self.waiting = done
                self.buffer.removeAll()
                self.requestNumber += 1
                let number = self.requestNumber
                self.queue.asyncAfter(deadline: .now() + (r.timeout ?? self.timeout)) {
                    if self.waiting != nil, self.requestNumber == number { self.end(URLError(.timedOut)) }
                }
                let connection = self.connection ?? self.open(host, port)
                connection.send(content: Self.bytes(r, host: host, port: port), completion: .contentProcessed { error in
                    if let error, self.connection === connection { self.end(error) }
                })
            }
        }
    }

    private func open(_ host: String, _ port: NWEndpoint.Port) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        let new = NWConnection(host: NWEndpoint.Host(host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        connection = new
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, self.connection === new else { return }
            switch state {
            // Waiting means refused or no route, which won't get better while someone looks at the screen.
            case .failed(let error), .waiting(let error): self.end(error)
            default: break
            }
        }
        new.start(queue: queue)
        read(new)
        return new
    }

    /// Always reading, as that is how a close is noticed.
    private func read(_ from: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, finished, error in
            guard let self, self.connection === from else { return }
            if let data { self.buffer.append(data) }
            if let response = Self.response(in: self.buffer) {
                self.buffer.removeAll()
                let done = self.waiting
                self.waiting = nil
                done?.resume(returning: response)
            }
            if finished || error != nil { self.end(TVError.connectionLost) } else { self.read(from) }
        }
    }

    private func end(_ error: Error) {
        connection?.cancel()
        connection = nil
        let done = waiting
        waiting = nil
        done?.resume(throwing: error)
    }

    private static func bytes(_ r: HTTPRequest, host: String, port: NWEndpoint.Port) -> Data {
        let path = (r.url.path.isEmpty ? "/" : r.url.path) + (r.url.query.map { "?" + $0 } ?? "")
        var lines = ["\(r.method) \(path) HTTP/1.1", "Host: \(host):\(port.rawValue)", "Connection: keep-alive", "Content-Length: \(r.body.count)"]
        lines += r.headers.map { "\($0): \($1)" }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + r.body
    }

    /// Nil until all of it has arrived.
    private static func response(in data: Data) -> HTTPResponse? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2, let status = Int(first[1]) else { return nil }
        let length = lines.dropFirst().compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "content-length" ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let body = data[end.upperBound...]
        return body.count >= length ? HTTPResponse(status: status, body: Data(body.prefix(length))) : nil
    }
}
