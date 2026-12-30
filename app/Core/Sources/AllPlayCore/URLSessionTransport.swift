import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 5) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        // Finding a TV asks many of its ports at once, and those that wait for their turn would time out.
        configuration.httpMaximumConnectionsPerHost = 20
        session = URLSession(configuration: configuration)
    }

    public func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        var request = URLRequest(url: r.url)
        request.httpMethod = r.method
        if let timeout = r.timeout { request.timeoutInterval = timeout }
        request.httpBody = r.body.isEmpty ? nil : r.body
        for (name, value) in r.headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        return HTTPResponse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    }
}
