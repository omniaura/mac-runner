import Foundation
import XCTest
@testable import MacRunner

private final class MockPfctlExecutor: NetworkCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [(arguments: [String], stdin: String?)] = []
    var exitCode: Int32 = 0
    var output: String = ""

    func runPfctl(arguments: [String], stdin: String?) throws -> (exitCode: Int32, output: String) {
        lock.lock()
        calls.append((arguments, stdin))
        let rc = exitCode
        let out = output
        lock.unlock()
        return (rc, out)
    }
}

final class NetworkIsolationTests: XCTestCase {
    func testDefaultIsolatedModeBlocksRFC1918LinkLocalLoopbackAndMDNS() throws {
        let vmID = UUID()
        let rules = try PacketFilterRuleGenerator.generateRules(for: .isolatedDefault, vmID: vmID)

        XCTAssertTrue(rules.contains("10.0.0.0/8"))
        XCTAssertTrue(rules.contains("172.16.0.0/12"))
        XCTAssertTrue(rules.contains("192.168.0.0/16"))
        XCTAssertTrue(rules.contains("fc00::/7"))
        XCTAssertTrue(rules.contains("169.254.0.0/16"))
        XCTAssertTrue(rules.contains("127.0.0.0/8"))
        XCTAssertTrue(rules.contains("224.0.0.251/32"))
        XCTAssertTrue(rules.contains("ff02::fb/128"))
        XCTAssertTrue(rules.contains("port 5353"))
        XCTAssertTrue(rules.contains("block drop in quick on bridge100 from any to <mac_runner_blocked_lan>"))
        XCTAssertTrue(rules.contains("pass in quick on bridge100 from any to !<mac_runner_blocked_lan> keep state"))
    }

    func testEgressTunnelModeRoutesThroughWireGuardAndDefaultDeniesLeaks() throws {
        let tunnel = EgressTunnelConfig(
            provider: .wireguard,
            interfaceName: "utun7",
            endpoint: "relay.compute.example:51820",
            publicKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            allowedIPs: ["0.0.0.0/0", "::/0"],
            dnsServers: ["1.1.1.1"],
            mtu: 1420
        )
        let policy = VMNetworkPolicy(mode: .egressTunnel, egressTunnel: tunnel)
        let rules = try PacketFilterRuleGenerator.generateRules(for: policy)

        XCTAssertTrue(rules.contains("block drop in quick on bridge100 from any to <mac_runner_blocked_lan>"))
        XCTAssertTrue(rules.contains("pass in quick on bridge100 route-to (utun7) inet from any to 0.0.0.0/0 keep state"))
        XCTAssertTrue(rules.contains("pass in quick on bridge100 route-to (utun7) inet6 from any to ::/0 keep state"))
        XCTAssertTrue(rules.contains("block drop in quick on bridge100 all"))
    }

    func testRejectsEgressTunnelWithoutConfigOrUnblockedLAN() {
        let missingTunnel = VMNetworkPolicy(mode: .egressTunnel, egressTunnel: nil)
        XCTAssertThrowsError(try missingTunnel.validate())

        let leakyLAN = VMNetworkPolicy(mode: .isolated, blockRFC1918: false)
        XCTAssertThrowsError(try leakyLAN.validate())

        let badMTU = EgressTunnelConfig(interfaceName: "wg0", mtu: 500)
        XCTAssertThrowsError(try badMTU.validate())

        let badEndpoint = EgressTunnelConfig(interfaceName: "wg0", endpoint: "not a valid endpoint")
        XCTAssertThrowsError(try badEndpoint.validate())
    }

    func testNetworkIsolationServiceAppliesAndFlushesAnchor() async throws {
        let mock = MockPfctlExecutor()
        let service = NetworkIsolationService(executor: mock)
        let vmID = UUID()

        let rendered = try await service.applyPolicy(.isolatedDefault, for: vmID)
        XCTAssertTrue(rendered.contains("mac_runner_blocked_lan"))
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertEqual(mock.calls[0].arguments, ["-a", "\(PacketFilterRuleGenerator.anchorName)/\(vmID.uuidString)", "-f", "-"])
        XCTAssertEqual(mock.calls[0].stdin, rendered)

        try await service.removePolicy(for: vmID)
        XCTAssertEqual(mock.calls.count, 2)
        XCTAssertEqual(mock.calls[1].arguments, ["-a", "\(PacketFilterRuleGenerator.anchorName)/\(vmID.uuidString)", "-F", "all"])
    }

    func testDeclarativeConfigParsesComputeAndEgressTunnelWhileStayingBackwardCompatible() throws {
        let yaml = """
        version: 1
        settings:
          isolation: none
        compute:
          operating-mode: idle-only
          max-vm-slots: 2
          network-mode: egress-tunnel
          egress_tunnel:
            provider: wireguard
            interface: wg0
            endpoint: relay.example.net:51820
            allowed-ips:
              - 0.0.0.0/0
            dns:
              - 1.1.1.1
            mtu: 1420
        runners:
          - name: mac-ci
            repo: example/repo
        """
        let config = try DeclarativeConfig.parse(yaml)
        XCTAssertEqual(config.compute?.operatingMode, .idleOnly)
        XCTAssertEqual(config.compute?.maxVMSlots, 2)

        let policy = try config.resolvedVMNetworkPolicy()
        XCTAssertEqual(policy.mode, .egressTunnel)
        XCTAssertEqual(policy.egressTunnel?.interfaceName, "wg0")
        XCTAssertEqual(policy.egressTunnel?.endpoint, "relay.example.net:51820")

        // Rejects > 2 max-vm-slots
        let invalidSlots = """
        version: 1
        compute:
          max-vm-slots: 4
        runners: []
        """
        XCTAssertThrowsError(try DeclarativeConfig.parse(invalidSlots))
    }
}
