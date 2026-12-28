import Network
import XCTest

/// The Apple TV: which model runs the client, where its files go, how its app is described, and the pairing
/// service the companion picks (ManualPairing), whose code the person types.
final class AppleTVTests: XCTestCase {
    let tv = Device(name: "Living Room", udid: "t", kind: .appleTV)

    func testOnlyThe2026ModelIsSupported() {
        XCTAssertTrue(tv.isSupported(model: "AppleTV18,1"))
        XCTAssertTrue(tv.isSupported(model: nil))
        for old in ["AppleTV14,1", "AppleTV11,1", "AppleTV6,2", "AppleTV5,3"] {
            XCTAssertFalse(tv.isSupported(model: old), old)
            XCTAssertEqual(tv.unsupportedReason(model: old), "Not supported: Slashplayed needs the 2026 Apple TV 4K.")
        }
        XCTAssertNil(tv.unsupportedReason(model: "AppleTV18,1"))
        XCTAssertEqual(tv.blockedFlavors(model: "AppleTV18,1"), [])
    }

    func testNamesAndPlatform() {
        XCTAssertEqual(tv.platform, "tvos")
        XCTAssertEqual(tv.noun, "Apple TV")
        XCTAssertFalse(tv.kind.hasUSB)
        XCTAssertFalse(USBLink.supportsUSB3(kind: .appleTV, model: "AppleTV18,1"))
        XCTAssertFalse(tv.connectionDroppedProblem(during: "the install").message.contains("USB"))
        // The device list is cached by the kind's raw value.
        XCTAssertEqual(Device.Kind(rawValue: tv.kind.rawValue), .appleTV)
    }

    /// The companion's data root, the scripts' (scripts/platform.sh), and the app's (shims/sphome.h) are one path.
    func testDataRootIsTheAppsOwn() throws {
        XCTAssertEqual(tv.dataRoot, "Library/Caches/Slashplayed/")
        for kind in [Device.Kind.headset, .iPad, .iPhone] { XCTAssertEqual(Device(name: "", udid: "", kind: kind).dataRoot, "") }
        let repo = ClientAssemblyTests.repo
        let header = try String(contentsOf: repo.appending(path: "shims/sphome.h"), encoding: .utf8)
        XCTAssertTrue(header.contains("#define SP_DATA_ROOT \"/\(tv.dataRoot.dropLast())\""))
        let script = try String(contentsOf: repo.appending(path: "scripts/platform.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("SP_DATA_ROOT=\(tv.dataRoot)\n"))
    }

    /// ClientAssembly's keys for each platform are scripts/platform.sh's: its sp_plist fills the same template.
    func testInfoPlistMatchesTheScripts() async throws {
        let repo = ClientAssemblyTests.repo
        for platform in [ClientAssembly.Platform.tvos, .ios, .xros] { for name in ["Info.plist", "helper/Info.plist", "tunnel/Info.plist"] {
            let template = repo.appending(path: "apps/client/\(name)")
            let out = FileManager.default.temporaryDirectory.appending(path: "sp-plist-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let r = try await Shell.run("/bin/sh", ["-c", "cd \"$1\" && . scripts/platform.sh && sp_plist \"$2\" \"$3\" com.example.sp && echo \"version=$SP_VERSION\"",
                                                    "sh", repo.path, template.path, out.path],
                                        env: ["SP_PLATFORM": platform.name])
            let version = String(decoding: r.stdout, as: UTF8.self).split(separator: "=").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            let ours = ClientAssembly.infoPlist(template: try String(contentsOf: template, encoding: .utf8), bundleID: "com.example.sp",
                                                platform: platform, version: version)
            let a = try PropertyListSerialization.propertyList(from: Data(ours.utf8), format: nil) as? NSDictionary
            let b = try PropertyListSerialization.propertyList(from: Data(contentsOf: out), format: nil) as? NSDictionary
            XCTAssertNotNil(a)
            XCTAssertEqual(a, b, "\(platform.name) \(name)")
            XCTAssertFalse(ours.contains("@"), "\(platform.name) \(name) has a placeholder left")
            if name == "helper/Info.plist" {
                // tvOS's installd refuses the point the others use (the 2026 Apple TV, tvOS 27.3).
                XCTAssertEqual((a?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String,
                               platform == .tvos ? "com.apple.services" : "com.apple.ar.viewer", platform.name)
            }
        } }
    }

    private func service(_ name: String?, _ model: String?) -> ManualPairing.Service { .init(name: name, model: model) }

    func testPairingServiceChoice() {
        let pick = { (s: [ManualPairing.Service]) in ManualPairing.choose(s, deviceName: "Living Room")?.name }
        XCTAssertNil(ManualPairing.choose([], deviceName: "Living Room"))
        XCTAssertEqual(pick([service("Bedroom", "AppleTV18,1"), service("Living Room", "AppleTV18,1")]), "Living Room")
        // Renamed since devicectl listed it: the only one there is it (its UDID is checked after).
        XCTAssertEqual(pick([service("Den", "AppleTV18,1")]), "Den")
        XCTAssertNotNil(ManualPairing.choose([service(nil, nil)], deviceName: "Living Room"))
        // Two to guess between, two of one name, or a headset on its own page: none.
        XCTAssertNil(ManualPairing.choose([service("Den", nil), service("Bedroom", nil)], deviceName: "Living Room"))
        XCTAssertNil(ManualPairing.choose([service("Living Room", nil), service("Living Room", nil)], deviceName: "Living Room"))
        XCTAssertNil(ManualPairing.choose([service("Living Room", "RealityDevice14,1")], deviceName: "Living Room"))
    }

    func testPairingCode() {
        XCTAssertEqual(ManualPairing.code("012345"), "012345")
        XCTAssertEqual(ManualPairing.code(" 012 345\n"), "012345")
        for bad in ["", "12345", "1234567", "12a456", "１２３４５６"] { XCTAssertNil(ManualPairing.code(bad), bad) }
    }

    func testSocketAddress() throws {
        let data = try XCTUnwrap(ManualPairing.sockaddr(.hostPort(host: .ipv4(.init("192.0.2.7")!), port: 49152)))
        let address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
        XCTAssertEqual(data.count, MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(address.sin_family, sa_family_t(AF_INET))
        XCTAssertEqual(UInt16(bigEndian: address.sin_port), 49152)
        XCTAssertEqual(UInt32(bigEndian: address.sin_addr.s_addr), 0xC000_0207)
        XCTAssertNil(ManualPairing.sockaddr(.hostPort(host: "example.com", port: 1)))
    }

    /// Finds a service of the type by its TXT record, and its address, on this Mac: what the companion does
    /// while the Apple TV's page is open.
    func testFindsAServiceAndItsAddress() async throws {
        let name = "Test TV \(UUID().uuidString.prefix(8))"
        let listener = try NWListener(using: .tcp)
        listener.service = .init(name: name, type: "_sptest._tcp", txtRecord: NWTXTRecord(["name": name, "model": "AppleTV18,1"]))
        listener.newConnectionHandler = { $0.start(queue: .global()) }
        listener.start(queue: .global())
        defer { listener.cancel() }
        let found = try await withThrowingTaskGroup(of: NWEndpoint?.self) { group in
            group.addTask { try await ManualPairing.find(deviceName: name, type: "_sptest._tcp") }
            group.addTask { try await Task.sleep(for: .seconds(15)); return nil }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        guard let found else { throw XCTSkip("no Bonjour here (a sandbox, or local network access not allowed)") }
        let data = try await ManualPairing.address(of: found)
        let address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
        XCTAssertEqual(UInt16(bigEndian: address.sin_port), listener.port?.rawValue)
    }
}
