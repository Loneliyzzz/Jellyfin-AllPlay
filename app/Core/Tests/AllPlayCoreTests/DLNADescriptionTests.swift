import Foundation
import Testing
@testable import AllPlayCore

private let base = URL(string: "http://192.0.2.5:49152/d/desc.xml")!

private func service(_ control: String, type: String = "AVTransport") -> String {
    """
    <serviceList><service><serviceType>urn:schemas-upnp-org:service:\(type):1</serviceType>
    <controlURL>\(control)</controlURL></service></serviceList>
    """
}

private func description(_ device: String, root: String = "") -> Data {
    Data("""
    <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0">\(root)
    <device><friendlyName>Room TV</friendlyName>\(device)</device></root>
    """.utf8)
}

@Suite struct DLNADescriptionTests {
    @Test func parsesRelativeControlURL() throws {
        let d = try DLNADescription.parse(description(service("/AVT/control")), from: base)
        #expect(d.name == "Room TV")
        #expect(d.avTransport.absoluteString == "http://192.0.2.5:49152/AVT/control")
    }

    @Test func honoursURLBase() throws {
        let xml = description(service("avt"), root: "<URLBase>http://192.0.2.5:9000/</URLBase>")
        #expect(try DLNADescription.parse(xml, from: base).avTransport.absoluteString == "http://192.0.2.5:9000/avt")
    }

    @Test func findsRendererInNestedDevice() throws {
        let nested = "<deviceList><device><friendlyName>Inner</friendlyName>\(service("/inner"))</device></deviceList>"
        let d = try DLNADescription.parse(description(nested), from: base)
        #expect(d.avTransport.absoluteString == "http://192.0.2.5:49152/inner")
        #expect(d.name == "Inner")
    }

    @Test func noAVTransportThrowsNotARenderer() {
        #expect(throws: TVError.notARenderer) {
            try DLNADescription.parse(description(service("/x", type: "ContentDirectory")), from: base)
        }
        #expect(throws: TVError.notARenderer) {
            try DLNADescription.parse(Data("not xml".utf8), from: base)
        }
    }
}
