import Foundation
import Testing
@testable import AllPlayCore

private let id = "0123456789abcdef0123456789abcdef"

@Suite struct ServerLinksTests {
    @Test(arguments: [
        ("https://jellyfin.example/jf/web/#/details?id=\(id)&serverId=ffffffffffffffffffffffffffffffff", "https://jellyfin.example/jf"),
        ("https://jellyfin.example/web/index.html#!/details?serverId=ffffffffffffffffffffffffffffffff&id=\(id)", "https://jellyfin.example"),
        (" http://jellyfin.example:8096/web/#/details?id=\(id)\n", "http://jellyfin.example:8096"),
    ])
    func parsesBrowserLink(pasted: String, base: String) throws {
        #expect(try ServerItem.parse(pasted) == ServerItem(base: URL(string: base)!, itemID: id))
    }

    @Test(arguments: ["", "https://jellyfin.example/web/#/home", "https://jellyfin.example/web/#/details?id=123",
                      "https://jellyfin.example/web/#/list?serverId=\(id)", "jellyfin.example/web/#/details?id=\(id)"])
    func rejectsOtherLinks(pasted: String) {
        #expect(throws: TVError.badAddress) { try ServerItem.parse(pasted) }
    }

    @Test func buildsLinks() throws {
        let item = ServerItem(base: URL(string: "https://jellyfin.example/jf")!, itemID: id)
        let start = "https://jellyfin.example/jf/Videos/\(id)/stream"
        let converted = "?videoCodec=h264&audioCodec=aac&maxAudioChannels=2&maxHeight=1080&videoBitRate=8000000&deviceId=allplay-test&playSessionId=s1"
        #expect(serverMedia(item, .original, session: "s1").url.absoluteString == start + "?static=true")
        #expect(serverMedia(item, .mp4, session: "s1").url.absoluteString == start + ".mp4" + converted)
        #expect(serverMedia(item, .ts, session: "s1").url.absoluteString == start + ".ts" + converted)
        #expect(ServerFormat.allCases.map { serverMedia(item, $0, session: "s1").mime } == ["video/mp4", "video/mp4", "video/mpeg"])
    }
}
