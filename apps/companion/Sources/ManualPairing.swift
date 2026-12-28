import dnssd
import Foundation
import Network

/// Finds the pairing service an Apple TV offers while its Settings > Remotes and Devices > Remote App and
/// Devices page is open (_remotepairing-manual-pairing._tcp, the one Xcode pairs through): what Pairing makes
/// the device's record through, over the network, since an Apple TV 4K has no USB. The headset's launcher
/// browses for the same service itself (apps/client/sppair.m); an Apple TV's can't, as tvOS shows one app at a
/// time and the service goes when its page does.
///
/// Free of idevice, so the tests build it alone.
enum ManualPairing {
    static let serviceType = "_remotepairing-manual-pairing._tcp"
    /// Where the page is, for the words that send someone there.
    static let page = "Settings > Remotes and Devices > Remote App and Devices"

    /// A service found: what its TXT record says it is, and where.
    struct Service {
        var name: String?
        var model: String?
        var endpoint: NWEndpoint?
    }

    /// The service that's `deviceName`'s: the one of that name, else the only one there, unless it says it's
    /// something other than an Apple TV (a Vision Pro on its own page). Nil when that leaves none, or several to
    /// guess between. The record's peer is checked against the device's UDID afterwards (Pairing.makeOverNetwork).
    static func choose(_ services: [Service], deviceName: String) -> Service? {
        let tvs = services.filter { $0.model?.hasPrefix("AppleTV") ?? true }
        let named = tvs.filter { $0.name == deviceName }
        if named.count == 1 { return named[0] }
        return tvs.count == 1 ? tvs[0] : nil
    }

    /// Waits for `deviceName`'s service, for as long as the task runs (the person has to open the page).
    static func find(deviceName: String, type: String = serviceType) async throws -> NWEndpoint {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: parameters)
        browser.start(queue: .global(qos: .userInitiated))
        defer { browser.cancel() }
        while true {
            try Task.checkCancellation()
            if case .waiting(let error) = browser.state, case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
                throw Failure("macOS doesn't let Slashplayed Companion use the local network. Turn it on in System Settings > Privacy & Security > Local Network, then try again.")
            }
            let services = browser.browseResults.map { result -> Service in
                var service = Service(endpoint: result.endpoint)
                if case .bonjour(let txt) = result.metadata { (service.name, service.model) = (txt["name"], txt["model"]) }
                return service
            }
            if let endpoint = choose(services, deviceName: deviceName)?.endpoint { return endpoint }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// The address and port behind a Bonjour endpoint, by connecting to it (nothing is sent), as a sockaddr's
    /// bytes. IPv4 first: a link-local IPv6 address needs its interface with it.
    static func address(of endpoint: NWEndpoint) async throws -> Data {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        connection.start(queue: .global(qos: .userInitiated))
        defer { connection.cancel() }
        for _ in 0..<100 {
            try Task.checkCancellation()
            if connection.state == .ready, let data = connection.currentPath?.remoteEndpoint.flatMap(sockaddr) { return data }
            if case .failed(let error) = connection.state { throw Failure("Couldn't connect to the Apple TV's pairing service: \(error.localizedDescription)") }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure("The Apple TV's pairing service didn't answer. Keep its \(page) page open, and check it's on the same network as this Mac.")
    }

    /// An IPv4 host and port as sockaddr_in's bytes; nil for anything else.
    static func sockaddr(_ endpoint: NWEndpoint) -> Data? {
        guard case .hostPort(host: .ipv4(let host), port: let port) = endpoint else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.rawValue.bigEndian
        _ = withUnsafeMutableBytes(of: &address.sin_addr) { host.rawValue.copyBytes(to: $0) }
        return withUnsafeBytes(of: address) { Data($0) }
    }

    /// A typed code's digits, or nil when it isn't the six the Apple TV shows.
    static func code(_ typed: String) -> String? {
        let digits = typed.filter { !$0.isWhitespace && $0 != "-" }
        return digits.wholeMatch(of: /[0-9]{6}/) == nil ? nil : digits
    }
}
