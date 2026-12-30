import Foundation
#if canImport(Glibc)
import Glibc
private let datagram = Int32(SOCK_DGRAM.rawValue)
#else
import Darwin
private let datagram = SOCK_DGRAM
#endif

/// Asks one address whether it is a DLNA renderer. Sent only to that address, because iOS doesn't let sideloaded apps
/// send to a whole network.
public enum SSDPProbe {
    public static func locations(host: String, port: UInt16 = 1900, timeout: Double = 2) async -> [URL] {
        await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: search(host: host, port: port, timeout: timeout)) }
        }
    }

    private static func search(host: String, port: UInt16, timeout: Double) -> [URL] {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return [] }

        // Not connected: many TVs answer from another port than the one asked, and a connected socket drops those.
        let fd = socket(AF_INET, datagram, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var wait = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))

        let question = Array("""
        M-SEARCH * HTTP/1.1\r
        HOST: 239.255.255.250:1900\r
        MAN: "ssdp:discover"\r
        MX: 1\r
        ST: urn:schemas-upnp-org:device:MediaRenderer:1\r
        \r\n
        """.utf8)
        let sent = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, question, question.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == question.count else { return [] }

        var found: [URL] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { continue }
            if let url = location(in: String(decoding: buffer[0..<count], as: UTF8.self)), !found.contains(url) {
                found.append(url)
            }
        }
        return found
    }

    private static func location(in reply: String) -> URL? {
        for line in reply.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "location" {
                return URL(string: parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }
}
