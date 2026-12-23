import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Asks a home router over UPnP to let friends in. Most routers that don't understand the shorter way (NAT-PMP) speak
/// this one. Everything stays between the phone and its own router.
final class JamRouter: @unchecked Sendable {
    struct Service: Equatable {
        let type: String
        let control: String
    }

    /// Sent straight to the router, which answers with the address of its description.
    static func search(_ router: String) -> Data {
        Data(("M-SEARCH * HTTP/1.1\r\nHOST: \(router):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\n"
              + "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n").utf8)
    }

    /// Where the description is. Only ever on the router itself, whatever the answer says.
    static func description(in answer: Data, router: String) -> URL? {
        guard let text = String(data: answer, encoding: .utf8), text.hasPrefix("HTTP/1.") else { return nil }
        for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
            guard let url = URL(string: line.dropFirst(9).trimmingCharacters(in: .whitespaces)),
                  url.scheme == "http", url.host == router else { return nil }
            return url
        }
        return nil
    }

    static func services(in xml: String) -> [Service] {
        xml.components(separatedBy: "<service>").dropFirst().compactMap { block in
            guard let type = value("serviceType", in: block), let control = value("controlURL", in: block) else { return nil }
            return Service(type: type, control: control)
        }
    }

    static func value(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex) else { return nil }
        return xml[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private let description: URL
    private let own: JamEndpoint
    private let session: URLSession
    private var port: Service?

    init(description: URL, own: JamEndpoint) {
        self.description = description
        self.own = own
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        session = URLSession(configuration: config)
    }

    /// Opens this phone's port and says which address friends can use from outside. `v6` opens the IPv6 firewall too.
    func open(v6: JamEndpoint?, seconds: Int) async -> JamEndpoint? {
        guard let xml = await text(URLRequest(url: description)) else { return nil }
        let services = Self.services(in: xml)
        if let v6, let wall = services.first(where: { $0.type.contains(":WANIPv6FirewallControl:") }) {
            _ = await ask(wall, "AddPinhole", [("RemoteHost", ""), ("RemotePort", "0"), ("InternalClient", v6.address),
                                               ("InternalPort", "\(v6.port)"), ("Protocol", "17"), ("LeaseTime", "\(seconds)")])
        }
        guard let service = services.first(where: { $0.type.contains(":WANIPConnection:") || $0.type.contains(":WANPPPConnection:") }),
              let outside = await ask(service, "GetExternalIPAddress", []).flatMap({ Self.value("NewExternalIPAddress", in: $0) })
        else { return nil }
        let bytes = outside.split(separator: ".").compactMap { UInt8($0) }
        guard bytes.count == 4, let address = JamEndpoint(bytes: bytes, port: own.port), address.isPublic else { return nil }
        // Some routers only keep a port open for good, so the last try asks for that. Leaving the Jam closes it again.
        for lease in [seconds, 0] {
            let answer = await ask(service, "AddPortMapping", [
                ("NewRemoteHost", ""), ("NewExternalPort", "\(own.port)"), ("NewProtocol", "UDP"), ("NewInternalPort", "\(own.port)"),
                ("NewInternalClient", own.address), ("NewEnabled", "1"), ("NewPortMappingDescription", "MuseJRM Jam"),
                ("NewLeaseDuration", "\(lease)")
            ])
            if answer != nil {
                port = service
                return address
            }
        }
        return nil
    }

    func close() async {
        guard let port else { return }
        _ = await ask(port, "DeletePortMapping", [("NewRemoteHost", ""), ("NewExternalPort", "\(own.port)"), ("NewProtocol", "UDP")])
    }

    private func ask(_ service: Service, _ action: String, _ values: [(String, String)]) async -> String? {
        guard let found = URL(string: service.control, relativeTo: description)?.absoluteURL, found.host == description.host else { return nil }
        var request = URLRequest(url: found)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service.type)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let body = values.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        request.httpBody = Data(("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(service.type)\">"
            + body + "</u:\(action)></s:Body></s:Envelope>").utf8)
        return await text(request)
    }

    private func text(_ request: URLRequest) async -> String? {
        await withCheckedContinuation { done in
            session.dataTask(with: request) { data, response, _ in
                guard let data, data.count < 1_000_000, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    return done.resume(returning: nil)
                }
                done.resume(returning: String(decoding: data, as: UTF8.self))
            }.resume()
        }
    }
}
