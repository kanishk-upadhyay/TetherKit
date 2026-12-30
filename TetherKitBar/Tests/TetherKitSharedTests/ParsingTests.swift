import XCTest
@testable import TetherKitShared

final class ParsingTests: XCTestCase {
    func testRndisControlSignatures() {
        XCTAssertTrue(TetherParsing.isRndisControlSignature(interfaceClass: 0xE0, subClass: 0x01, protocol: 0x03))
        XCTAssertTrue(TetherParsing.isRndisControlSignature(interfaceClass: 0x02, subClass: 0x02, protocol: 0xFF))
        XCTAssertTrue(TetherParsing.isRndisControlSignature(interfaceClass: 0xEF, subClass: 0x01, protocol: 0x01))
        XCTAssertTrue(TetherParsing.isRndisControlSignature(interfaceClass: 0xEF, subClass: 0x04, protocol: 0x01))
        // Non-RNDIS classes (HID mouse, CDC Data, Mass Storage, standard ACM modem)
        XCTAssertFalse(TetherParsing.isRndisControlSignature(interfaceClass: 0x03, subClass: 0x01, protocol: 0x02))
        XCTAssertFalse(TetherParsing.isRndisControlSignature(interfaceClass: 0x0A, subClass: 0x00, protocol: 0x00))
        XCTAssertFalse(TetherParsing.isRndisControlSignature(interfaceClass: 0x08, subClass: 0x06, protocol: 0x50))
        XCTAssertFalse(TetherParsing.isRndisControlSignature(interfaceClass: 0x02, subClass: 0x02, protocol: 0x01))
    }

    func testRoutableIPv4() {
        XCTAssertTrue(TetherParsing.isRoutableIPv4("10.159.0.30"))
        XCTAssertTrue(TetherParsing.isRoutableIPv4("192.168.42.129"))
        XCTAssertTrue(TetherParsing.isRoutableIPv4("192.0.0.8"))
        XCTAssertFalse(TetherParsing.isRoutableIPv4(""))
        XCTAssertFalse(TetherParsing.isRoutableIPv4("169.254.12.34"))
        XCTAssertFalse(TetherParsing.isRoutableIPv4("192.0.0.1"))
        XCTAssertFalse(TetherParsing.isRoutableIPv4("192.0.0.2"))
        XCTAssertFalse(TetherParsing.isRoutableIPv4("999.1.1.1"))
        XCTAssertFalse(TetherParsing.isRoutableIPv4("10.0.1"))
    }

    func testGlobalIPv6() {
        XCTAssertTrue(TetherParsing.isGlobalIPv6("2409:40e3:1234::1"))
        XCTAssertFalse(TetherParsing.isGlobalIPv6("fe80::b411:9eff:fed3:1be3"))
        XCTAssertFalse(TetherParsing.isGlobalIPv6("fd00::1"))
        XCTAssertFalse(TetherParsing.isGlobalIPv6("::1"))
        XCTAssertFalse(TetherParsing.isGlobalIPv6(""))
    }

    func testNetworkServiceNameParsing() {
        let sample = """
        An asterisk (*) denotes that a network service is disabled.
        (1) Thunderbolt Bridge
        (Hardware Port: Thunderbolt Bridge, Device: bridge0)

        (2) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)
        """
        XCTAssertEqual(TetherParsing.parseNetworkServiceName(from: sample, forInterface: "en0"), "Wi-Fi")
        XCTAssertNil(TetherParsing.parseNetworkServiceName(from: sample, forInterface: "en9"))
    }

    func testRouteGetParsing() {
        let sample = """
           route to: ::
        destination: ::
               mask: default
            gateway: fe80::b411:9eff:fed3:1be3%en0
          interface: en0
        """
        let parsed = TetherParsing.parseRouteGet(sample)
        XCTAssertEqual(parsed?.gateway, "fe80::b411:9eff:fed3:1be3%en0")
        XCTAssertEqual(parsed?.interface, "en0")
        XCTAssertNil(TetherParsing.parseRouteGet("route: writing to routing socket: not in table"))
    }

    func testCommandParsingStrictness() {
        XCTAssertEqual(TetherParsing.parseCommand("start\n"), .start)
        XCTAssertEqual(TetherParsing.parseCommand("start-strict"), .startStrict)
        XCTAssertEqual(TetherParsing.parseCommand("stop"), .stop)
        XCTAssertEqual(TetherParsing.parseCommand("status"), .status)
        XCTAssertNil(TetherParsing.parseCommand("start --vid 1234"))
        XCTAssertNil(TetherParsing.parseCommand("rm -rf /"))
    }

    func testFormattingHelpers() {
        XCTAssertEqual(TetherParsing.formatSpeed(0, compact: false), "0 KB/s")
        XCTAssertEqual(TetherParsing.formatSpeed(0, compact: true), "0K")
        XCTAssertEqual(TetherParsing.formatSpeed(512, compact: false), "512 B/s")
        XCTAssertEqual(TetherParsing.formatSpeed(2048, compact: false), "2 KB/s")
        XCTAssertEqual(TetherParsing.formatSpeed(2048, compact: true), "2K")
        XCTAssertEqual(TetherParsing.formatSpeed(1_572_864, compact: false), "1.5 MB/s")
        XCTAssertEqual(TetherParsing.formatSpeed(1_572_864, compact: true), "1.5M")
        XCTAssertEqual(TetherParsing.formatTotalBytes(2_097_152), "2.0 MB")
        XCTAssertEqual(TetherParsing.formatDuration(45), "45s")
        XCTAssertEqual(TetherParsing.formatDuration(125), "2m 05s")
        XCTAssertEqual(TetherParsing.formatDuration(3661), "1h 01m")
    }

    func testDaemonStatusJSONRoundTrip() throws {
        let original = DaemonStatus(
            ok: true,
            state: .connected,
            interfaceName: "feth0",
            ipAddress: "10.159.0.30",
            router: "10.159.0.1",
            ipv6Mode: .paused,
            splitRoutesActive: true,
            strictIPv4: true,
            pid: 4242,
            cliVersion: "TetherKit 0.1.6",
            startedAt: 1_700_000_000
        )
        let data = original.encodedJSONLine()
        let decoded = try DaemonStatus.decode(from: data)
        XCTAssertEqual(decoded, original)
    }
}
