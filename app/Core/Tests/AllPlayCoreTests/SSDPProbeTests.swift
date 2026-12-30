import Foundation
import Testing
@testable import AllPlayCore
#if canImport(Glibc)
import Glibc
private let datagram = Int32(SOCK_DGRAM.rawValue)
#else
import Darwin
private let datagram = SOCK_DGRAM
#endif

/// A UDP socket on this machine, on a port the system picks.
private final class LocalSocket: @unchecked Sendable {
    let fd = socket(AF_INET, datagram, 0)
    let port: UInt16

    init() {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = self.fd
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(fd, $0, size)
                _ = getsockname(fd, $0, &size)
            }
        }
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { close(fd) }
}

@Suite struct SSDPProbeTests {
    @Test func ssdpReadsReplyFromAnotherPort() async throws {
        let listening = LocalSocket(), answering = LocalSocket()
        let tv = Task.detached { () -> String in
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let reply = Array("HTTP/1.1 200 OK\r\nST: x\r\nLocation: http://127.0.0.1:1/d.xml\r\n\r\n".utf8)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    let count = recvfrom(listening.fd, &buffer, buffer.count, 0, address, &size)
                    _ = sendto(answering.fd, reply, reply.count, 0, address, size)
                    return count
                }
            }
            return String(decoding: buffer[0..<max(0, count)], as: UTF8.self)
        }
        let found = await SSDPProbe.locations(host: "127.0.0.1", port: listening.port, timeout: 1)
        #expect(found == [URL(string: "http://127.0.0.1:1/d.xml")!])
        let asked = await tv.value
        #expect(asked.hasPrefix("M-SEARCH * HTTP/1.1\r\n"))
        #expect(asked.contains("ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n"))
    }

    @Test func ssdpTimesOutEmpty() async {
        let silent = LocalSocket()
        let start = Date()
        #expect(await SSDPProbe.locations(host: "127.0.0.1", port: silent.port, timeout: 1).isEmpty)
        #expect(Date().timeIntervalSince(start) < 3)
    }
}
