import Foundation
import XCTest
@testable import MacRunner

private final class MockPfctlExecutor: NetworkCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [(arguments: [String], stdin: String?)] = []
    var exitCode: Int32 = 0
    var anchorsOutput: String = "\(PacketFilterRuleGenerator.anchorName)/*\n"
    var enableOutput: String = "pf enabled\nToken : 987654321\n"

    func runPfctl(arguments: [String], stdin: String?) throws -> (exitCode: Int32, output: String) {
        lock.lock()
        calls.append((arguments, stdin))
        let rc = exitCode
        let anchors = anchorsOutput
        let enable = enableOutput
        lock.unlock()
        if arguments == ["-s", "Anchors"] {
            return (rc, anchors)
        }
        if arguments == ["-E"] {
            return (rc, enable)
        }
        return (rc, "")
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

        // Strict inet_pton CIDR/IP & Darwin IFNAMSIZ (15-char) checks
        XCTAssertThrowsError(try EgressTunnelConfig(interfaceName: "abcdefghijklmnop").validate()) // 16 chars
        XCTAssertThrowsError(try EgressTunnelConfig(interfaceName: "wg0", allowedIPs: ["10.0.0.0/999"]).validate())
        XCTAssertThrowsError(try EgressTunnelConfig(interfaceName: "wg0", allowedIPs: ["1.2.3/8"]).validate())
        XCTAssertThrowsError(try EgressTunnelConfig(interfaceName: "wg0", allowedIPs: [":::/64"]).validate())
        XCTAssertThrowsError(try EgressTunnelConfig(interfaceName: "wg0", dnsServers: ["999.999.999.999"]).validate())
    }

    func testNetworkIsolationServiceAppliesAndFlushesAnchor() async throws {
        let mock = MockPfctlExecutor()
        let service = NetworkIsolationService(executor: mock)
        let vmID = UUID()

        let rendered = try await service.applyPolicy(.isolatedDefault, for: vmID)
        XCTAssertTrue(rendered.contains("mac_runner_blocked_lan"))
        XCTAssertEqual(mock.calls.count, 3)
        XCTAssertEqual(mock.calls[0].arguments, ["-s", "Anchors"])
        XCTAssertEqual(mock.calls[1].arguments, ["-E"])
        XCTAssertEqual(mock.calls[2].arguments, ["-a", "\(PacketFilterRuleGenerator.anchorName)/\(vmID.uuidString)", "-f", "-"])
        XCTAssertEqual(mock.calls[2].stdin, rendered)

        try await service.removePolicy(for: vmID)
        XCTAssertEqual(mock.calls.count, 5)
        XCTAssertEqual(mock.calls[3].arguments, ["-a", "\(PacketFilterRuleGenerator.anchorName)/\(vmID.uuidString)", "-F", "all"])
        XCTAssertEqual(mock.calls[4].arguments, ["-X", "987654321"])
    }

    func testNetworkIsolationServiceFailsWhenMainRulesetLacksAnchor() async {
        let mock = MockPfctlExecutor()
        mock.anchorsOutput = "com.apple/*\n"
        let service = NetworkIsolationService(executor: mock)

        do {
            _ = try await service.applyPolicy(.isolatedDefault, for: UUID())
            XCTFail("Expected applyPolicy to fail when host pf ruleset lacks anchor")
        } catch let error as MacOSVMError {
            guard case .networkIsolationFailed(let msg) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(msg.contains(PacketFilterRuleGenerator.anchorName))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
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

        // resolvedSettings + export round-trip preserves compute & egress_tunnel
        let resolved = try config.resolvedSettings(.default)
        XCTAssertEqual(resolved.compute?.operatingMode, .idleOnly)
        XCTAssertEqual(resolved.compute?.maxVMSlots, 2)
        XCTAssertEqual(resolved.compute?.egressTunnel?.interfaceName, "wg0")
        let exported = DeclarativeConfig.export(runners: [], settings: resolved)
        XCTAssertEqual(exported.compute?.operatingMode, .idleOnly)
        XCTAssertEqual(exported.compute?.egressTunnel?.interfaceName, "wg0")

        // Applying only max-vm-slots preserves existing egress_tunnel & networkMode
        let slotOnlyYaml = """
        version: 1
        compute:
          max-vm-slots: 1
        runners: []
        """
        let updated = try DeclarativeConfig.parse(slotOnlyYaml).resolvedSettings(resolved)
        XCTAssertEqual(updated.compute?.maxVMSlots, 1)
        XCTAssertEqual(updated.compute?.networkMode, .egressTunnel)
        XCTAssertEqual(updated.compute?.egressTunnel?.interfaceName, "wg0")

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
