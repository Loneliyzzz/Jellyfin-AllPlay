import Foundation

/// The parts of a UPnP device description needed to play on it.
public struct DLNADescription: Equatable, Sendable {
    public var name: String
    public var avTransport: URL

    public init(name: String, avTransport: URL) {
        self.name = name
        self.avTransport = avTransport
    }

    public static func parse(_ xml: Data, from location: URL) throws -> DLNADescription {
        guard let root = try? XMLTree.parse(xml) else { throw TVError.notARenderer }
        let base = root.first("URLBase").flatMap { URL(string: $0.text) } ?? location
        guard let found = renderer(in: root),
              let url = URL(string: found.control, relativeTo: base)?.absoluteURL else { throw TVError.notARenderer }
        return DLNADescription(name: found.name, avTransport: url)
    }

    private static func renderer(in node: XMLTree) -> (name: String, control: String)? {
        if node.name == "device" {
            let service = node.child("serviceList")?.children.first {
                $0.child("serviceType")?.text.contains(":service:AVTransport:") == true
            }
            if let control = service?.child("controlURL")?.text, !control.isEmpty {
                return (node.child("friendlyName")?.text ?? "TV", control)
            }
        }
        for child in node.children {
            if let found = renderer(in: child) { return found }
        }
        return nil
    }
}
