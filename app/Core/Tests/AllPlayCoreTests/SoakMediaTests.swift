import Foundation
import Testing
@testable import AllPlayCore

private let item = ServerItem(base: URL(string: "https://jellyfin.example")!, itemID: "0123456789abcdef0123456789abcdef")
private func result(_ name: String, _ outcome: StepResult.Outcome) -> StepResult { StepResult(name: name, outcome: outcome, detail: "") }

@Suite struct SoakMediaTests {
    @Test func prefersTheServerInAFormatThatPlayed() {
        let steps = [result("play hls", .passed), result("server original", .passed), result("server mp4", .failed), result("server ts", .passed)]
        #expect(soakMedia(after: steps, item: item)?.url.path.hasSuffix("/stream.ts") == true)
    }

    @Test func fallsBackToTheLongSample() {
        #expect(soakMedia(after: [result("play hls", .passed), result("server mp4", .failed)], item: item)?.url == sampleHLS.url)
        #expect(soakMedia(after: [result("server mp4", .passed), result("play hls", .passed)], item: nil)?.url == sampleHLS.url)
    }

    @Test func nothingWhenOnlyTheShortSamplePlayed() {
        #expect(soakMedia(after: [result("play mp4", .passed), result("play hls", .failed)], item: item) == nil)
    }
}
