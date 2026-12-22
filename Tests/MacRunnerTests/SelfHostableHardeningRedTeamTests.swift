import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MacRunner

/// Adversarial Red-Team Verification Suite for the Self-Hostable Mac Hardening Loop:
/// - Gate 1: Zero-LAN, Zero-Home-IP Userspace Networking (`VZFileHandleNetworkDeviceAttachment`
///           + `UserspacePacketFilter` + fail-closed Ditto Egress Relay + `EgressPolicy` steer)
/// - Gate 2: Real macOS Seatbelt (`sandbox-exec`) containment + `_dittocompute` LaunchDaemon +
///           `HostSecurityPosture` / `public_pool` attestation fields
/// - Gate 3: Hard APFS disk quota eviction, host CPU/RAM owner headroom clamping, and
///           thermal (`.serious`/`.critical`) + interactive-user auto-pause/resume
final class SelfHostableHardeningRedTeamTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!

    override func setUpWithError() throws {
        // Place test workspace under system temporaryDirectory (/var/folders -> /private/var/folders),
        // strictly outside /Users so Seatbelt profiles denying /Users never collide with the lease root.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ditto-hardening-redteam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        baseImageURL = tempDir.appendingPathComponent("base-macos.img")
        try Data(repeating: 0x5A, count: 4096).write(to: baseImageURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Raw Frame Builders (Ethernet II + IPv4/IPv6 + TCP/UDP/ICMP/ARP)

    private static let guestMAC: [UInt8] = [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0x01]
    private static let gatewayMAC: [UInt8] = UserspaceNetworkBridgeConfig.defaultGatewayMAC

    private func buildIPv4TCPFrame(
        dstIP: String,
        dstPort: UInt16,
        srcIP: String = "198.18.0.10",
        srcPort: UInt16 = 54321,
        vlanID: UInt16? = nil,
        flagsFragment: UInt16 = 0x4000 // DF=1, MF=0, offset=0
    ) -> Data {
        var tcp = [UInt8](repeating: 0, count: 20)
        tcp[0] = UInt8(srcPort >> 8); tcp[1] = UInt8(srcPort & 0xFF)
        tcp[2] = UInt8(dstPort >> 8); tcp[3] = UInt8(dstPort & 0xFF)
        tcp[12] = 0x50 // data offset = 5 (20 bytes)
        tcp[13] = 0x02 // SYN
        return buildIPv4Frame(dstIP: dstIP, srcIP: srcIP, proto: 6, l4Payload: tcp, vlanID: vlanID, flagsFragment: flagsFragment)
    }

    private func buildIPv4UDPFrame(
        dstIP: String,
        dstPort: UInt16,
        srcIP: String = "198.18.0.10",
        srcPort: UInt16 = 54321,
        dstMAC: [UInt8]? = nil
    ) -> Data {
        var udp = [UInt8](repeating: 0, count: 12)
        udp[0] = UInt8(srcPort >> 8); udp[1] = UInt8(srcPort & 0xFF)
        udp[2] = UInt8(dstPort >> 8); udp[3] = UInt8(dstPort & 0xFF)
        udp[4] = 0; udp[5] = 12
        return buildIPv4Frame(dstIP: dstIP, srcIP: srcIP, proto: 17, l4Payload: udp, dstMAC: dstMAC)
    }

    private func buildIPv4ICMPFrame(
        dstIP: String,
        icmpType: UInt8,
        icmpCode: UInt8 = 0,
        srcIP: String = "198.18.0.10"
    ) -> Data {
        var icmp = [UInt8](repeating: 0, count: 8)
        icmp[0] = icmpType
        icmp[1] = icmpCode
        return buildIPv4Frame(dstIP: dstIP, srcIP: srcIP, proto: 1, l4Payload: icmp)
    }

    private func buildIPv4Frame(
        dstIP: String,
        srcIP: String,
        proto: UInt8,
        l4Payload: [UInt8],
        dstMAC: [UInt8]? = nil,
        vlanID: UInt16? = nil,
        flagsFragment: UInt16 = 0x4000
    ) -> Data {
        let src = UserspacePacketFilter.parseIPv4(srcIP)!
        let dst = UserspacePacketFilter.parseIPv4(dstIP)!
        let totalLen = UInt16(20 + l4Payload.count)

        var frame: [UInt8] = []
        frame.append(contentsOf: dstMAC ?? Self.gatewayMAC)
        frame.append(contentsOf: Self.guestMAC)
        if let vlanID {
            frame.append(contentsOf: [0x81, 0x00, UInt8(vlanID >> 8), UInt8(vlanID & 0xFF)])
        }
        frame.append(contentsOf: [0x08, 0x00]) // EtherType IPv4

        var ip = [UInt8](repeating: 0, count: 20)
        ip[0] = 0x45 // version 4, IHL 5
        ip[2] = UInt8(totalLen >> 8); ip[3] = UInt8(totalLen & 0xFF)
        ip[6] = UInt8(flagsFragment >> 8); ip[7] = UInt8(flagsFragment & 0xFF)
        ip[8] = 64 // TTL
        ip[9] = proto
        ip[12] = UInt8((src >> 24) & 0xFF); ip[13] = UInt8((src >> 16) & 0xFF)
        ip[14] = UInt8((src >> 8) & 0xFF); ip[15] = UInt8(src & 0xFF)
        ip[16] = UInt8((dst >> 24) & 0xFF); ip[17] = UInt8((dst >> 16) & 0xFF)
        ip[18] = UInt8((dst >> 8) & 0xFF); ip[19] = UInt8(dst & 0xFF)

        frame.append(contentsOf: ip)
        frame.append(contentsOf: l4Payload)
        return Data(frame)
    }

    private func buildIPv6TCPFrame(
        dstIPv6: String,
        dstPort: UInt16,
        srcIPv6: String = "2001:db8::10",
        srcPort: UInt16 = 54321,
        insertFragmentHeader: Bool = false
    ) -> Data {
        let srcData = UserspacePacketFilter.parseIPv6(srcIPv6)!
        let dstData = UserspacePacketFilter.parseIPv6(dstIPv6)!

        var tcp = [UInt8](repeating: 0, count: 20)
        tcp[0] = UInt8(srcPort >> 8); tcp[1] = UInt8(srcPort & 0xFF)
        tcp[2] = UInt8(dstPort >> 8); tcp[3] = UInt8(dstPort & 0xFF)
        tcp[12] = 0x50
        tcp[13] = 0x02

        var payload: [UInt8] = []
        let firstNextHeader: UInt8
        if insertFragmentHeader {
            firstNextHeader = 44 // Fragment Extension Header
            payload.append(contentsOf: [6, 0, 0, 0, 0, 0, 0, 1]) // next=TCP(6)
        } else {
            firstNextHeader = 6 // TCP
        }
        payload.append(contentsOf: tcp)

        var frame: [UInt8] = []
        frame.append(contentsOf: Self.gatewayMAC)
        frame.append(contentsOf: Self.guestMAC)
        frame.append(contentsOf: [0x86, 0xDD]) // EtherType IPv6

        var ipv6 = [UInt8](repeating: 0, count: 40)
        ipv6[0] = 0x60 // version 6
        let payLen = UInt16(payload.count)
        ipv6[4] = UInt8(payLen >> 8); ipv6[5] = UInt8(payLen & 0xFF)
        ipv6[6] = firstNextHeader
        ipv6[7] = 64 // Hop limit
        for i in 0..<16 {
            ipv6[8 + i] = srcData[i]
            ipv6[24 + i] = dstData[i]
        }

        frame.append(contentsOf: ipv6)
        frame.append(contentsOf: payload)
        return Data(frame)
    }

    private func buildIPv6UDPFrame(dstIPv6: String, dstPort: UInt16) -> Data {
        let srcData = UserspacePacketFilter.parseIPv6("2001:db8::10")!
        let dstData = UserspacePacketFilter.parseIPv6(dstIPv6)!

        var udp = [UInt8](repeating: 0, count: 12)
        udp[0] = 0xD4; udp[1] = 0x31
        udp[2] = UInt8(dstPort >> 8); udp[3] = UInt8(dstPort & 0xFF)
        udp[4] = 0; udp[5] = 12

        var frame: [UInt8] = []
        frame.append(contentsOf: Self.gatewayMAC)
        frame.append(contentsOf: Self.guestMAC)
        frame.append(contentsOf: [0x86, 0xDD])

        var ipv6 = [UInt8](repeating: 0, count: 40)
        ipv6[0] = 0x60
        ipv6[4] = 0; ipv6[5] = 12
        ipv6[6] = 17 // UDP
        ipv6[7] = 64
        for i in 0..<16 {
            ipv6[8 + i] = srcData[i]
            ipv6[24 + i] = dstData[i]
        }
        frame.append(contentsOf: ipv6)
        frame.append(contentsOf: udp)
        return Data(frame)
    }

    private func buildARPRequestFrame(targetIP: String) -> Data {
        let senderIP = UserspacePacketFilter.parseIPv4("198.18.0.10")!
        let target = UserspacePacketFilter.parseIPv4(targetIP)!
        var frame = [UInt8](repeating: 0, count: 42)
        for i in 0..<6 { frame[i] = 0xFF } // Broadcast MAC
        for i in 0..<6 { frame[6 + i] = Self.guestMAC[i] }
        frame[12] = 0x08; frame[13] = 0x06 // ARP
        frame[14] = 0x00; frame[15] = 0x01 // Ethernet
        frame[16] = 0x08; frame[17] = 0x00 // IPv4
        frame[18] = 6; frame[19] = 4
        frame[20] = 0x00; frame[21] = 0x01 // Request
        for i in 0..<6 { frame[22 + i] = Self.guestMAC[i] }
        frame[28] = UInt8((senderIP >> 24) & 0xFF); frame[29] = UInt8((senderIP >> 16) & 0xFF)
        frame[30] = UInt8((senderIP >> 8) & 0xFF); frame[31] = UInt8(senderIP & 0xFF)
        frame[38] = UInt8((target >> 24) & 0xFF); frame[39] = UInt8((target >> 16) & 0xFF)
        frame[40] = UInt8((target >> 8) & 0xFF); frame[41] = UInt8(target & 0xFF)
        return Data(frame)
    }

    // MARK: - GATE 1: Userspace Packet Filter, Fail-Closed Relay & EgressPolicy Red-Team Tests

    func testGate1RedTeamDropsAllForbiddenLANLoopbackMetadataMulticastAndAbuseFrames() throws {
        let relay = MockEgressRelayTransport(endpoint: "egress.ditto.network:443", isConnected: true)
        let bridge = try UserspaceNetworkBridge(
            config: UserspaceNetworkBridgeConfig(allowedRelayDNSServers: ["1.1.1.1"], maxICMPEchoPerSecond: 2),
            relay: relay
        )
        defer { bridge.stop() }

        let forbiddenCases: [(label: String, frame: Data, expected: UserspacePacketDropReason)] = [
            ("IPv4 loopback 127.0.0.1", buildIPv4TCPFrame(dstIP: "127.0.0.1", dstPort: 8080), .loopback),
            ("RFC1918 192.168.1.1", buildIPv4TCPFrame(dstIP: "192.168.1.1", dstPort: 80), .rfc1918),
            ("RFC1918 10.0.0.1", buildIPv4TCPFrame(dstIP: "10.0.0.1", dstPort: 22), .rfc1918),
            ("RFC1918 172.16.0.1", buildIPv4TCPFrame(dstIP: "172.16.0.1", dstPort: 443), .rfc1918),
            ("Cloud metadata 169.254.169.254", buildIPv4TCPFrame(dstIP: "169.254.169.254", dstPort: 80), .linkLocalOrMetadata),
            ("CGNAT 100.64.0.1", buildIPv4TCPFrame(dstIP: "100.64.0.1", dstPort: 443), .cgnat),
            ("Broadcast 255.255.255.255", buildIPv4UDPFrame(dstIP: "255.255.255.255", dstPort: 67), .broadcast),
            ("Unspecified 0.0.0.0", buildIPv4TCPFrame(dstIP: "0.0.0.0", dstPort: 80), .unspecifiedAddress),
            ("IPv6 link-local fe80::1", buildIPv6TCPFrame(dstIPv6: "fe80::1", dstPort: 443), .linkLocalOrMetadata),
            ("IPv6 loopback ::1", buildIPv6TCPFrame(dstIPv6: "::1", dstPort: 8080), .loopback),
            ("IPv6 ULA fc00::1", buildIPv6TCPFrame(dstIPv6: "fc00::1", dstPort: 443), .ula),
            ("IPv4-mapped IPv6 ::ffff:192.168.1.1", buildIPv6TCPFrame(dstIPv6: "::ffff:192.168.1.1", dstPort: 80), .ipv4MappedIPv6),
            ("NAT64 prefix 64:ff9b::192.168.1.1", buildIPv6TCPFrame(dstIPv6: "64:ff9b::192.168.1.1", dstPort: 80), .nat64Prefix),
            ("mDNS 224.0.0.251:5353", buildIPv4UDPFrame(dstIP: "224.0.0.251", dstPort: 5353), .mdns),
            ("IPv6 mDNS ff02::fb:5353", buildIPv6UDPFrame(dstIPv6: "ff02::fb", dstPort: 5353), .mdns),
            ("Multicast SSDP 239.255.255.250:1900", buildIPv4UDPFrame(dstIP: "239.255.255.250", dstPort: 1900), .multicast),
            ("SMTP abuse port 25", buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 25), .smtpAbusePort),
            ("SMTP abuse port 465", buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 465), .smtpAbusePort),
            ("SMTP abuse port 587", buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 587), .smtpAbusePort),
            ("IPv6 SMTP abuse port 25", buildIPv6TCPFrame(dstIPv6: "2606:4700:4700::1111", dstPort: 25), .smtpAbusePort),
            ("Non-relay DNS hijack 8.8.8.8:53", buildIPv4UDPFrame(dstIP: "8.8.8.8", dstPort: 53), .nonRelayDNSHijack),
            ("Non-relay DoT hijack 8.8.8.8:853", buildIPv4TCPFrame(dstIP: "8.8.8.8", dstPort: 853), .nonRelayDNSHijack),
            ("Raw ICMP redirect (non-echo)", buildIPv4ICMPFrame(dstIP: "1.1.1.1", icmpType: 5), .icmpNonEcho),
            ("802.1Q VLAN-tagged RFC1918 bypass", buildIPv4TCPFrame(dstIP: "192.168.1.1", dstPort: 80, vlanID: 100), .rfc1918),
            ("IPv4 fragmented packet port-hide", buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 443, flagsFragment: 0x2000), .fragmentedPacket),
            ("IPv6 fragment extension header", buildIPv6TCPFrame(dstIPv6: "2606:4700:4700::1111", dstPort: 443, insertFragmentHeader: true), .fragmentedPacket),
            ("ARP probe for host LAN 192.168.1.1", buildARPRequestFrame(targetIP: "192.168.1.1"), .arpNonGateway),
        ]

        for testCase in forbiddenCases {
            let decision = bridge.processGuestFrame(testCase.frame, now: 100.0)
            XCTAssertEqual(
                decision,
                .drop(testCase.expected),
                "Expected '\(testCase.label)' to be dropped with \(testCase.expected), got \(decision)"
            )
        }

        // Zero forbidden frames may ever reach the egress relay.
        XCTAssertTrue(relay.sentFrames.isEmpty, "100% of forbidden frames must be dropped before relay")

        // ICMP echo flood protection: 2 allowed per second, 3rd dropped as icmpFlood.
        let echoFrame = buildIPv4ICMPFrame(dstIP: "1.1.1.1", icmpType: 8, icmpCode: 0)
        XCTAssertTrue(bridge.processGuestFrame(echoFrame, now: 200.0).isForwarded)
        XCTAssertTrue(bridge.processGuestFrame(echoFrame, now: 200.1).isForwarded)
        XCTAssertEqual(bridge.processGuestFrame(echoFrame, now: 200.2), .drop(.icmpFlood))

        // Allowed relay DNS (1.1.1.1:53) succeeds and routes through relay.
        let allowedDNS = buildIPv4UDPFrame(dstIP: "1.1.1.1", dstPort: 53)
        XCTAssertTrue(bridge.processGuestFrame(allowedDNS, now: 200.3).isForwarded)

        // Virtual gateway ARP is handled locally inside userspace without touching host LAN.
        let gwARP = buildARPRequestFrame(targetIP: UserspaceNetworkBridgeConfig.defaultGatewayIPv4)
        if case .localARPReply(let reply) = bridge.processGuestFrame(gwARP, now: 200.4) {
            XCTAssertEqual(reply.count, 42)
        } else {
            XCTFail("Expected local userspace ARP reply for virtual gateway")
        }
    }

    func testGate1PublicHTTPSRoutesStrictlyToRelayAndFailsClosedWhenOfflineOrUnconfigured() throws {
        let httpsFrame = buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 443)

        // 1. Live relay over real AF_UNIX SOCK_DGRAM socketpair
        let relay = MockEgressRelayTransport(endpoint: "egress.ditto.network:443", isConnected: true)
        let bridge = try UserspaceNetworkBridge(relay: relay)
        try bridge.start()
        defer { bridge.stop() }

        // Write guest frame into the VZFileHandleNetworkDeviceAttachment guest handle end of the socketpair
        try bridge.guestFileHandle.write(contentsOf: httpsFrame)

        // Wait up to 2s for the userspace bridge loop to read, inspect, and forward to relay
        let deadline = Date().addingTimeInterval(2.0)
        while relay.sentFrames.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(relay.sentFrames.count, 1, "Public HTTPS 1.1.1.1:443 must forward to Ditto Egress Relay via socketpair")
        XCTAssertEqual(relay.sentFrames.first, httpsFrame)

        // 2. Relay goes offline mid-session -> fail-closed (NEVER falls back to host NAT)
        relay.setConnected(false)
        let offlineDecision = bridge.processGuestFrame(httpsFrame)
        XCTAssertEqual(offlineDecision, .drop(.relayDisconnected))
        XCTAssertEqual(relay.sentFrames.count, 1)

        // 3. Unconfigured relay (nil) -> fail-closed immediately
        let unconfiguredBridge = try UserspaceNetworkBridge(relay: nil)
        defer { unconfiguredBridge.stop() }
        XCTAssertEqual(unconfiguredBridge.processGuestFrame(httpsFrame), .drop(.relayUnconfigured))
    }

    func testGate1Tier2AndMultiTenantUnconditionallyRejectHostNATAndDirectResidentialPolicy() throws {
        // 1. Default egress_policy is ditto_relay across models and configs
        XCTAssertEqual(VMNetworkPolicy.egressTunnelDefault.egressPolicy, .dittoRelay)
        XCTAssertEqual(VMNetworkPolicy.egressTunnelDefault.attachmentKind, .userspaceFileHandle)
        XCTAssertEqual(VMSecurityPolicy.tier2Confidential.networkPolicy.mode, .egressTunnel)
        XCTAssertEqual(VMSecurityPolicy.tier2Confidential.networkPolicy.egressPolicy, .dittoRelay)
        XCTAssertEqual(VMSecurityPolicy.strictMultiTenant.networkPolicy.mode, .egressTunnel)
        XCTAssertEqual(VMSecurityPolicy.strictMultiTenant.networkPolicy.egressPolicy, .dittoRelay)

        // 2. Tier 2 & multi-tenant MUST unconditionally reject VZNATNetworkDeviceAttachment (.isolated / hostNAT)
        let natPolicy = VMSecurityPolicy(
            allowHostFolderMounts: false,
            allowClipboardSharing: false,
            wipeEphemeralDiskOnTeardown: true,
            networkPolicy: .isolatedDefault,
            allowSerialConsoleLogging: false,
            allowHostFramebufferCapture: false,
            requireInGuestEncryptedStorage: true,
            requireInGuestE2ETunnel: true,
            secureWipeOnTeardown: true
        )
        XCTAssertFalse(natPolicy.isTier2LockdownCompliant)
        XCTAssertThrowsError(try natPolicy.validateForMultiTenant())
        XCTAssertThrowsError(try natPolicy.validateForTier2Confidential())

        // Even egressTunnel mode with useUserspaceBridge == false (hostNAT) must be rejected
        let natTunnelPolicy = VMSecurityPolicy(
            allowHostFolderMounts: false,
            allowClipboardSharing: false,
            wipeEphemeralDiskOnTeardown: true,
            networkPolicy: VMNetworkPolicy(
                mode: .egressTunnel,
                egressTunnel: .defaultDittoRelay,
                useUserspaceBridge: false
            ),
            allowSerialConsoleLogging: false,
            allowHostFramebufferCapture: false,
            requireInGuestEncryptedStorage: true,
            requireInGuestE2ETunnel: true,
            secureWipeOnTeardown: true
        )
        XCTAssertThrowsError(try natTunnelPolicy.validateForMultiTenant())
        XCTAssertThrowsError(try natTunnelPolicy.validateForTier2Confidential())

        // VMDeviceLockdownPlan reflects userspace bridge vs rejected host NAT
        let tier2Profile = VMProfile(
            name: "tier2-userspace-net",
            baseImagePath: baseImageURL.path,
            quota: VMQuota(vcpus: 2, memoryBytes: 2 * 1_073_741_824, diskBytes: 16 * 1_073_741_824),
            securityPolicy: .tier2Confidential
        )
        let plan = VMDeviceLockdownPlan.plan(for: tier2Profile)
        XCTAssertTrue(plan.isTier2LockedDown)
        XCTAssertTrue(plan.usesUserspaceNetworkBridge)
        XCTAssertFalse(plan.usesHostNAT)
        XCTAssertEqual(plan.networkAttachment, .userspaceFileHandle)

        // Air-gapped (.none) remains valid with 0 NICs
        let airGappedPolicy = VMSecurityPolicy(
            allowHostFolderMounts: false,
            allowClipboardSharing: false,
            wipeEphemeralDiskOnTeardown: true,
            networkPolicy: .airGapped
        )
        XCTAssertNoThrow(try airGappedPolicy.validateForMultiTenant())

        // 3. EgressPolicy steer: direct_residential is modeled on the wire (egress_policy)
        //    but FAIL-CLOSED REJECTED today across policy validation, YAML config, and userspace bridge!
        let directResNet = VMNetworkPolicy(
            mode: .egressTunnel,
            egressTunnel: .defaultDittoRelay,
            useUserspaceBridge: true,
            egressPolicy: .directResidential
        )
        XCTAssertThrowsError(try directResNet.validate())

        // Wire JSON round-trip uses "egress_policy": "direct_residential" and "ditto_relay"
        let encodedDirect = try JSONEncoder().encode(directResNet)
        let directJSON = String(decoding: encodedDirect, as: UTF8.self)
        XCTAssertTrue(directJSON.contains("\"egress_policy\":\"direct_residential\""))

        let encodedDefault = try JSONEncoder().encode(VMNetworkPolicy.egressTunnelDefault)
        let defaultJSON = String(decoding: encodedDefault, as: UTF8.self)
        XCTAssertTrue(defaultJSON.contains("\"egress_policy\":\"ditto_relay\""))

        // Declarative YAML rejects egress_policy: direct_residential today and defaults to ditto_relay
        let directYAML = """
        version: 1
        compute:
          egress_policy: direct_residential
        runners: []
        """
        XCTAssertThrowsError(try DeclarativeConfig.parse(directYAML))

        let defaultYAML = """
        version: 1
        compute:
          operating-mode: idle-only
        runners: []
        """
        let parsedDefault = try DeclarativeConfig.parse(defaultYAML)
        XCTAssertEqual(parsedDefault.resolvedEgressPolicy(), .dittoRelay)
        XCTAssertEqual(try parsedDefault.resolvedVMNetworkPolicy().egressPolicy, .dittoRelay)

        // UserspaceNetworkBridge with direct_residential STILL unconditionally drops LAN/metadata/SMTP
        // AND fail-closed drops public HTTPS with .directResidentialNotAuthorized!
        let relay = MockEgressRelayTransport(isConnected: true)
        let directBridge = try UserspaceNetworkBridge(
            config: UserspaceNetworkBridgeConfig(egressPolicy: .directResidential),
            relay: relay
        )
        defer { directBridge.stop() }
        XCTAssertEqual(
            directBridge.processGuestFrame(buildIPv4TCPFrame(dstIP: "192.168.1.1", dstPort: 80)),
            .drop(.rfc1918),
            "Packet filter must remain unconditional even under direct_residential"
        )
        XCTAssertEqual(
            directBridge.processGuestFrame(buildIPv4TCPFrame(dstIP: "169.254.169.254", dstPort: 80)),
            .drop(.linkLocalOrMetadata)
        )
        XCTAssertEqual(
            directBridge.processGuestFrame(buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 25)),
            .drop(.smtpAbusePort)
        )
        XCTAssertEqual(
            directBridge.processGuestFrame(buildIPv4TCPFrame(dstIP: "1.1.1.1", dstPort: 443)),
            .drop(.directResidentialNotAuthorized),
            "direct_residential must fail-closed today"
        )
        XCTAssertTrue(relay.sentFrames.isEmpty)
    }

    // MARK: - GATE 2: Real macOS Seatbelt (`sandbox-exec`) Execution & Posture Tests

    func testGate2RealSeatbeltSandboxBlocksUserHomeAndOutsideWritesWhileAllowingScopedLeaseDir() throws {
        // Ensure /usr/bin/sandbox-exec is available on macOS
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: WorkerSandbox.sandboxExecPath),
            "/usr/bin/sandbox-exec must exist on macOS"
        )

        let scopedLeaseRoot = tempDir.appendingPathComponent("scoped-leases", isDirectory: true)
        try FileManager.default.createDirectory(at: scopedLeaseRoot, withIntermediateDirectories: true)

        // Synthetic outside target (outside scopedLeaseRoot and outside /Users)
        let outsideTargetDir = tempDir.appendingPathComponent("outside-forbidden", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideTargetDir, withIntermediateDirectories: true)
        let outsideSentinel = outsideTargetDir.appendingPathComponent("forbidden-write.txt")

        let sandboxConfig = WorkerSandboxConfig(
            leaseDataRoot: scopedLeaseRoot.path,
            serviceUser: "_dittocompute",
            egressRelayEndpoint: "egress.ditto.network:443",
            controlPlaneEndpoint: "api.ditto.network:443",
            workerBinaryPath: "/bin/sh",
            allowLoopbackIPC: false
        )
        let profile = try WorkerSandbox.generateSeatbeltProfile(config: sandboxConfig)
        XCTAssertTrue(profile.contains("(version 1)"))
        XCTAssertTrue(profile.contains("(deny default)"))
        XCTAssertTrue(profile.contains("(deny file-read* file-write* (subpath \"/Users\"))"))
        XCTAssertTrue(profile.contains("(deny file-read* file-write* (subpath \"/Volumes\"))"))
        XCTAssertTrue(profile.contains("(deny file-write* (subpath \"/Applications\"))"))
        XCTAssertTrue(profile.contains("(deny file-write* (subpath \"/Library/LaunchDaemons\"))"))

        // 1. Reading /Users, $HOME, and ~/.aws / ~/.ssh MUST fail inside Seatbelt
        //    (Note: probes directory listing only — NEVER reads or logs any secret file contents!)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for alwaysExistingProtectedDir in ["/Users", home] {
            let probe = try WorkerSandbox.runSandboxed(
                profileContent: profile,
                executablePath: "/bin/ls",
                arguments: [alwaysExistingProtectedDir]
            )
            XCTAssertNotEqual(probe.exitCode, 0, "Listing \(alwaysExistingProtectedDir) must fail inside Seatbelt sandbox")
            XCTAssertTrue(
                probe.output.localizedCaseInsensitiveContains("Operation not permitted") ||
                    probe.output.localizedCaseInsensitiveContains("Permission denied"),
                "Expected EPERM on \(alwaysExistingProtectedDir), got: \(probe.output)"
            )
        }

        for sensitiveRel in [".aws", ".ssh"] {
            let probePath = "\(home)/\(sensitiveRel)"
            let existsOnHost = FileManager.default.fileExists(atPath: probePath)
            let probeRes = try WorkerSandbox.runSandboxed(
                profileContent: profile,
                executablePath: "/bin/ls",
                arguments: [probePath]
            )
            XCTAssertNotEqual(probeRes.exitCode, 0, "Accessing ~/\(sensitiveRel) must fail inside Seatbelt sandbox")
            if existsOnHost {
                XCTAssertTrue(
                    probeRes.output.localizedCaseInsensitiveContains("Operation not permitted") ||
                        probeRes.output.localizedCaseInsensitiveContains("Permission denied"),
                    "Expected EPERM on existing ~/\(sensitiveRel), got: \(probeRes.output)"
                )
            } else {
                // On clean CI runners where ~/.aws does not exist, XNU may return ENOENT or EPERM.
                XCTAssertTrue(
                    probeRes.output.localizedCaseInsensitiveContains("Operation not permitted") ||
                        probeRes.output.localizedCaseInsensitiveContains("Permission denied") ||
                        probeRes.output.localizedCaseInsensitiveContains("No such file or directory"),
                    "Expected EPERM/ENOENT on absent ~/\(sensitiveRel), got: \(probeRes.output)"
                )
            }
        }

        // 2. Writing outside the scoped lease directory MUST fail with EPERM and never create the file
        let outsideWrite = try WorkerSandbox.runSandboxed(
            profileContent: profile,
            executablePath: "/bin/sh",
            arguments: ["-c", "echo escaped > '\(outsideSentinel.path)'"]
        )
        XCTAssertNotEqual(outsideWrite.exitCode, 0, "Writing outside scoped lease dir must fail inside Seatbelt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideSentinel.path))

        // 3. Reading & writing INSIDE the scoped lease directory MUST succeed cleanly
        let insideSentinel = scopedLeaseRoot.appendingPathComponent("lease-ok.txt")
        let insideWriteAndRead = try WorkerSandbox.runSandboxed(
            profileContent: profile,
            executablePath: "/bin/sh",
            arguments: ["-c", "printf 'lease-rw-verified' > '\(insideSentinel.path)' && /bin/cat '\(insideSentinel.path)'"]
        )
        XCTAssertEqual(insideWriteAndRead.exitCode, 0, "R/W inside scoped lease dir failed: \(insideWriteAndRead.output)")
        XCTAssertEqual(insideWriteAndRead.output, "lease-rw-verified")
        XCTAssertEqual(try String(contentsOf: insideSentinel, encoding: .utf8), "lease-rw-verified")

        // 4. Seatbelt rejects leaseDataRoot inside /Users
        let badConfig = WorkerSandboxConfig(leaseDataRoot: "/Users/victim/leases")
        XCTAssertThrowsError(try WorkerSandbox.generateSeatbeltProfile(config: badConfig))
    }

    func testGate2DaemonBundleCLIParsingAndPublicPoolPostureAttestation() throws {
        // 1. CLI parsing for sandbox-profile, install-daemon --user _dittocompute, sidecar --sandbox
        let sbCmd = try SandboxProfileCommand.parse([
            "--lease-root", "/var/lib/ditto-compute/leases",
            "--user", "_dittocompute",
            "--egress-relay", "egress.ditto.network:443"
        ]).get()
        XCTAssertEqual(sbCmd.serviceUser, "_dittocompute")

        let daemonCmd = try InstallDaemonCommand.parse([
            "--user", "_dittocompute",
            "--sandbox",
            "--json"
        ]).get()
        XCTAssertEqual(daemonCmd.serviceUser, "_dittocompute")
        XCTAssertTrue(daemonCmd.sandbox)
        XCTAssertTrue(daemonCmd.json)

        let sidecarCmd = try SidecarCommand.parse(
            ["--sandbox", "--lease-root", "/var/lib/ditto-compute/leases"],
            environment: ["SIDECAR_TOKEN": "9f8e7d6c5b4a392817263544536271809f8e7d6c"]
        ).get()
        XCTAssertTrue(sidecarCmd.sandbox)

        // 2. LaunchDaemon plist + _dittocompute setup script generation
        let bundle = try WorkerSandbox.generateDaemonBundle(config: daemonCmd.toSandboxConfig())
        XCTAssertEqual(bundle.serviceUser, "_dittocompute")
        XCTAssertTrue(bundle.launchDaemonPlist.contains("<string>_dittocompute</string>"))
        XCTAssertTrue(bundle.launchDaemonPlist.contains("/usr/bin/sandbox-exec"))
        XCTAssertTrue(bundle.setupScript.contains("UserShell /usr/bin/false"))
        XCTAssertTrue(bundle.setupScript.contains("NFSHomeDirectory /var/empty"))

        // 3. Unprivileged worker user detection logic
        XCTAssertFalse(WorkerSandbox.isUnprivilegedWorkerUser(euid: 0, username: "root", consoleUserUID: 501, seatbeltActive: true))
        XCTAssertTrue(WorkerSandbox.isUnprivilegedWorkerUser(euid: 450, username: "_dittocompute", consoleUserUID: 501, seatbeltActive: false))
        XCTAssertTrue(WorkerSandbox.isUnprivilegedWorkerUser(euid: 502, username: "worker", consoleUserUID: 501, seatbeltActive: false))
        XCTAssertFalse(WorkerSandbox.isUnprivilegedWorkerUser(euid: 501, username: "owner", consoleUserUID: 501, seatbeltActive: false))
        XCTAssertTrue(WorkerSandbox.isUnprivilegedWorkerUser(euid: 501, username: "owner", consoleUserUID: 501, seatbeltActive: true))

        // 4. Signed attestation & security-check posture fields for Ditto public_pool gating
        let isolatedPosture = makeHealthyPosture(
            userspaceNetworkIsolated: true,
            egressRelayEnforced: true,
            egressPolicy: .dittoRelay,
            unprivilegedWorkerUser: true,
            seatbeltSandboxActive: true
        )
        XCTAssertTrue(isolatedPosture.publicPoolIsolationReady)
        XCTAssertTrue(isolatedPosture.publicPoolBlockingReasons.isEmpty)

        let secReport = SecurityCheckReport(
            requestedTier: .tier2Confidential,
            satisfied: true,
            highestEligibleTier: isolatedPosture.highestEligibleTier,
            blockingReasons: [],
            posture: isolatedPosture
        )
        let secJSON = String(decoding: try JSONEncoder().encode(secReport), as: UTF8.self)
        XCTAssertTrue(secJSON.contains("\"userspaceNetworkIsolated\":true"))
        XCTAssertTrue(secJSON.contains("\"egressRelayEnforced\":true"))
        XCTAssertTrue(secJSON.contains("\"unprivilegedWorkerUser\":true"))
        XCTAssertTrue(secJSON.contains("\"seatbeltSandboxActive\":true"))

        // Tier2AttestationVerifier.verify(..., policy: .publicPoolTier2) accepts full self-hostable posture
        let fullReport = try makeSignedReport(posture: isolatedPosture, challenge: "pool-nonce-1")
        let poolOK = Tier2AttestationVerifier.verify(
            fullReport,
            policy: .publicPoolTier2,
            expectedChallenge: "pool-nonce-1"
        )
        XCTAssertTrue(poolOK.isValid, "Expected public_pool admission pass, got: \(poolOK.failureReasons)")

        // Rejects if Seatbelt sandbox is inactive, host NAT is used, or direct_residential is attempted
        let noSandboxReport = try makeSignedReport(
            posture: makeHealthyPosture(
                userspaceNetworkIsolated: false,
                egressRelayEnforced: false,
                egressPolicy: .directResidential,
                unprivilegedWorkerUser: false,
                seatbeltSandboxActive: false
            ),
            challenge: "pool-nonce-2"
        )
        let poolBlocked = Tier2AttestationVerifier.verify(
            noSandboxReport,
            policy: .publicPoolTier2,
            expectedChallenge: "pool-nonce-2"
        )
        XCTAssertFalse(poolBlocked.isValid)
        XCTAssertTrue(poolBlocked.failureReasons.contains("userspace-network-isolation-not-enforced"))
        XCTAssertTrue(poolBlocked.failureReasons.contains("egress-relay-not-enforced"))
        XCTAssertTrue(poolBlocked.failureReasons.contains("egress-policy-not-authorized-for-public-pool:direct_residential"))
        XCTAssertTrue(poolBlocked.failureReasons.contains("unprivileged-worker-user-not-enforced"))
        XCTAssertTrue(poolBlocked.failureReasons.contains("seatbelt-sandbox-not-active"))
    }

    // MARK: - GATE 3: APFS Disk Quota Cap, Host Headroom & Thermal/Activity Auto-Pause Tests

    func testGate3DiskQuotaBreachRejectsCloneAndEvictsActiveLease() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-disk-quota", isDirectory: true)
        let cloneMgr = APFSCloneManager(rootDirectory: vmRoot)

        // 1. Oversized base image rejected at clone creation time with .diskQuotaExceeded
        XCTAssertThrowsError(
            try cloneMgr.createEphemeralSnapshot(
                vmID: UUID(),
                baseImageURL: baseImageURL,
                maxDiskBytes: 1024 // baseImageURL is 4096 bytes
            )
        ) { error in
            guard case MacOSVMError.diskQuotaExceeded(let used, let limit) = error else {
                return XCTFail("Expected diskQuotaExceeded, got \(error)")
            }
            XCTAssertGreaterThanOrEqual(used, 4096)
            XCTAssertEqual(limit, 1024)
        }

        // 2. Active lease that exceeds its disk cap during execution is terminated & wiped
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: cloneMgr,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attest = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest-disk", isDirectory: true),
            forceSoftwareFallback: true
        )
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attest,
            guardrails: HostGuardrailPolicy(
                maxDiskBytesPerVM: 32 * 1_073_741_824,
                reservedHostCPUCores: 2,
                reservedHostMemoryBytes: 4 * 1_073_741_824
            )
        )

        let req = ComputeLeaseRequest(
            tenantID: "tenant-disk-abuser",
            vmProfile: VMProfile(
                name: "disk-abuser-vm",
                baseImagePath: baseImageURL.path,
                quota: VMQuota(vcpus: 2, memoryBytes: 4 * 1_073_741_824, diskBytes: 16 * 1_073_741_824),
                securityPolicy: .strictMultiTenant
            )
        )
        let (lease, _) = try await leaseManager.requestLease(req)
        XCTAssertEqual(lease.status, .active)
        let vm = await vmManager.vm(id: lease.vmID!)
        XCTAssertNotNil(vm)

        // Simulate guest growing its ephemeral workspace to 256 KiB and enforce a tight 64 KiB cap
        let bloatedFile = URL(fileURLWithPath: vm!.workspaceDirectory).appendingPathComponent("runaway-write.bin")
        try Data(repeating: 0xFF, count: 256 * 1024).write(to: bloatedFile)

        let evictedReceipts = try await leaseManager.enforceActiveDiskQuotas(maxDiskBytesOverride: 64 * 1024)
        XCTAssertEqual(evictedReceipts.count, 1)
        XCTAssertEqual(evictedReceipts[0].payload.status, .terminated)
        XCTAssertTrue(evictedReceipts[0].payload.terminationReason?.contains("disk-quota-exceeded") == true)
        XCTAssertTrue(LeaseReceipt.verify(evictedReceipts[0]))

        // Ephemeral workspace was wiped and hardware slot freed
        XCTAssertFalse(FileManager.default.fileExists(atPath: vm!.workspaceDirectory))
        let slots = await vmManager.slotSummary()
        XCTAssertEqual(slots.activeSlots, 0)
    }

    func testGate3HostHeadroomClampingPreventsOverAllocation() async throws {
        // Default policy reserves at least 2 CPU cores + 4 GiB RAM for the Mac owner and caps disk at 32 GiB
        let policy = HostGuardrailPolicy.default
        XCTAssertEqual(policy.reservedHostCPUCores, 2)
        XCTAssertEqual(policy.reservedHostMemoryBytes, 4 * 1_073_741_824)
        XCTAssertEqual(policy.maxDiskBytesPerVM, 32 * 1_073_741_824)

        // 8-core, 16 GiB Mac -> max allocatable to VMs is 6 cores, 12 GiB RAM, 32 GiB disk
        let oversized = VMQuota(vcpus: 8, memoryBytes: 16 * 1_073_741_824, diskBytes: 128 * 1_073_741_824)
        let clamped = try policy.clampedQuota(
            oversized,
            hostPhysicalCPUs: 8,
            hostMemoryBytes: 16 * 1_073_741_824
        )
        XCTAssertEqual(clamped.vcpus, 6)
        XCTAssertEqual(clamped.memoryBytes, 12 * 1_073_741_824)
        XCTAssertEqual(clamped.diskBytes, 32 * 1_073_741_824)

        // Host with only 3 cores cannot spare minimum 2 vCPUs after reserving 2 cores -> throws hostHeadroomExceeded
        XCTAssertThrowsError(
            try policy.clampedQuota(
                VMQuota(vcpus: 2, memoryBytes: 2 * 1_073_741_824, diskBytes: 16 * 1_073_741_824),
                hostPhysicalCPUs: 3,
                hostMemoryBytes: 8 * 1_073_741_824
            )
        ) { error in
            guard case MacOSVMError.hostHeadroomExceeded = error else {
                return XCTFail("Expected hostHeadroomExceeded, got \(error)")
            }
        }

        // LeaseManager enforces owner headroom cumulatively across active leases
        let vmRoot = tempDir.appendingPathComponent("vms-headroom", isDirectory: true)
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(hostPhysicalCPUs: 8, hostMemoryBytes: 16 * 1_073_741_824),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 8,
            hostMemoryBytes: 16 * 1_073_741_824
        )
        let attest = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest-headroom", isDirectory: true),
            forceSoftwareFallback: true
        )
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attest,
            guardrails: policy
        )

        // Requesting 7 cores on an 8-core Mac (leaving only 1 core < 2 reserved) is rejected
        let greedyReq = ComputeLeaseRequest(
            tenantID: "greedy",
            vmProfile: VMProfile(
                name: "greedy-vm",
                baseImagePath: baseImageURL.path,
                quota: VMQuota(vcpus: 7, memoryBytes: 4 * 1_073_741_824, diskBytes: 16 * 1_073_741_824),
                securityPolicy: .strictMultiTenant
            )
        )
        let (greedyLease, _) = try await leaseManager.requestLease(greedyReq)
        XCTAssertEqual(greedyLease.status, .rejected)
        XCTAssertTrue(greedyLease.rejectionReasons.contains(.hostHeadroomExceeded))

        // Requesting 64 GiB disk (> 32 GiB default cap) is rejected with .diskQuotaExceeded
        let bigDiskReq = ComputeLeaseRequest(
            tenantID: "big-disk",
            vmProfile: VMProfile(
                name: "big-disk-vm",
                baseImagePath: baseImageURL.path,
                quota: VMQuota(vcpus: 2, memoryBytes: 4 * 1_073_741_824, diskBytes: 64 * 1_073_741_824),
                securityPolicy: .strictMultiTenant
            )
        )
        let (bigDiskLease, _) = try await leaseManager.requestLease(bigDiskReq)
        XCTAssertEqual(bigDiskLease.status, .rejected)
        XCTAssertTrue(bigDiskLease.rejectionReasons.contains(.diskQuotaExceeded))

        // Fitting VM (4 vCPUs, 8 GiB RAM, 32 GiB disk) is admitted; second 4-vCPU VM is rejected (would leave 0 cores)
        let fitReq1 = ComputeLeaseRequest(
            tenantID: "fit-1",
            vmProfile: VMProfile(
                name: "fit-vm-1",
                baseImagePath: baseImageURL.path,
                quota: VMQuota(vcpus: 4, memoryBytes: 8 * 1_073_741_824, diskBytes: 32 * 1_073_741_824),
                securityPolicy: .strictMultiTenant
            )
        )
        let (fit1, _) = try await leaseManager.requestLease(fitReq1)
        XCTAssertEqual(fit1.status, .active)

        let fitReq2 = ComputeLeaseRequest(
            tenantID: "fit-2",
            vmProfile: VMProfile(
                name: "fit-vm-2",
                baseImagePath: baseImageURL.path,
                quota: VMQuota(vcpus: 4, memoryBytes: 4 * 1_073_741_824, diskBytes: 16 * 1_073_741_824),
                securityPolicy: .strictMultiTenant
            )
        )
        let (fit2, _) = try await leaseManager.requestLease(fitReq2)
        XCTAssertEqual(fit2.status, .rejected)
        XCTAssertTrue(fit2.rejectionReasons.contains(.hostHeadroomExceeded))
    }

    func testGate3ThermalSeriousCriticalAndInteractiveActivityPauseDrainAndResumeCleanly() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-thermal", isDirectory: true)
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attest = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest-thermal", isDirectory: true),
            forceSoftwareFallback: true
        )
        let guardrails = HostGuardrailPolicy(
            maxDiskBytesPerVM: 32 * 1_073_741_824,
            reservedHostCPUCores: 2,
            reservedHostMemoryBytes: 4 * 1_073_741_824,
            pauseOnThermalLevel: .serious,
            interactiveUserActivityThresholdSeconds: 300
        )
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attest,
            guardrails: guardrails
        )

        func makeReq(_ name: String) -> ComputeLeaseRequest {
            ComputeLeaseRequest(
                tenantID: "tenant-\(name)",
                vmProfile: VMProfile(
                    name: name,
                    baseImagePath: baseImageURL.path,
                    quota: VMQuota(vcpus: 2, memoryBytes: 4 * 1_073_741_824, diskBytes: 16 * 1_073_741_824),
                    securityPolicy: .strictMultiTenant
                )
            )
        }

        // 1. Nominal thermal + idle owner (600s idle >= 300s) -> admits cleanly
        let coolIdle = HostProtectionSnapshot(
            thermalState: .nominal,
            interactiveUserIdleSeconds: 600,
            guardrails: guardrails
        )
        let (activeLease, _) = try await leaseManager.requestLease(makeReq("cool-1"), protection: coolIdle)
        XCTAssertEqual(activeLease.status, .active)

        // 2. Thermal spikes to .serious -> admission flips to paused and active lease gracefully drains
        let seriousSnap = HostProtectionSnapshot(
            thermalState: .serious,
            interactiveUserIdleSeconds: 600,
            guardrails: guardrails
        )
        let statusSerious = try await leaseManager.nodeStatus(protection: seriousSnap)
        XCTAssertFalse(statusSerious.admittingLeases)
        XCTAssertTrue(statusSerious.blockedReasons.contains(.thermalPressure))

        let drainReceipts = try await leaseManager.enforceHostProtections(seriousSnap, terminateDrainingImmediately: false)
        XCTAssertEqual(drainReceipts.count, 1)
        XCTAssertEqual(drainReceipts[0].payload.status, .draining)
        XCTAssertTrue(drainReceipts[0].payload.terminationReason?.contains("thermal-pressure") == true)

        let (rejectedSerious, _) = try await leaseManager.requestLease(makeReq("blocked-serious"), protection: seriousSnap)
        XCTAssertEqual(rejectedSerious.status, .rejected)
        XCTAssertTrue(rejectedSerious.rejectionReasons.contains(.thermalPressure))

        // 3. Thermal spikes to .critical -> rejects admission and escalates draining to termination
        let criticalSnap = HostProtectionSnapshot(
            thermalState: .critical,
            interactiveUserIdleSeconds: 600,
            guardrails: guardrails
        )
        let criticalTerms = try await leaseManager.enforceHostProtections(criticalSnap, terminateDrainingImmediately: true)
        XCTAssertEqual(criticalTerms.count, 1)
        XCTAssertEqual(criticalTerms[0].payload.status, .terminated)

        // 4. Interactive owner starts typing/moving mouse (15s idle < 300s) -> admission paused
        let userActiveSnap = HostProtectionSnapshot(
            thermalState: .nominal,
            interactiveUserIdleSeconds: 15,
            guardrails: guardrails
        )
        let (rejectedUserActive, _) = try await leaseManager.requestLease(makeReq("blocked-user"), protection: userActiveSnap)
        XCTAssertEqual(rejectedUserActive.status, .rejected)
        XCTAssertTrue(rejectedUserActive.rejectionReasons.contains(.hostUserActive))

        // 5. Mac cools back to .fair (< .serious) and owner is idle again (400s >= 300s) -> resumes cleanly!
        let recoveredSnap = HostProtectionSnapshot(
            thermalState: .fair,
            interactiveUserIdleSeconds: 400,
            guardrails: guardrails
        )
        let statusRecovered = try await leaseManager.nodeStatus(protection: recoveredSnap)
        XCTAssertTrue(statusRecovered.admittingLeases)
        XCTAssertTrue(statusRecovered.blockedReasons.isEmpty)
        XCTAssertNotNil(statusRecovered.hostSecurityPosture)

        let (resumedLease, _) = try await leaseManager.requestLease(makeReq("resumed-ok"), protection: recoveredSnap)
        XCTAssertEqual(resumedLease.status, .active)
    }

    // MARK: - Review Hardening Regression Tests

    func testReviewFixesSingleQuoteInjectionRelayResponseDeliveryLargeOutputAndFailClosedQuotas() async throws {
        // 1. Single quotes in sandbox paths must be rejected to prevent shell injection in root setup script
        let sqLeaseConfig = WorkerSandboxConfig(leaseDataRoot: "/var/lib/ditto'; id; '")
        XCTAssertThrowsError(try WorkerSandbox.generateSeatbeltProfile(config: sqLeaseConfig))
        XCTAssertThrowsError(
            try WorkerSandbox.generateDaemonBundle(
                config: WorkerSandboxConfig(leaseDataRoot: "/var/lib/ditto-compute/leases"),
                seatbeltProfilePath: "/Library/Application Support/DittoCompute/worker'; id; '.sb"
            )
        )

        // 2. UserspaceNetworkBridge delivers inbound relay frames back to the guest socketpair
        let relay = MockEgressRelayTransport(endpoint: "egress.ditto.network:443", isConnected: true)
        let bridge = try UserspaceNetworkBridge(
            config: UserspaceNetworkBridgeConfig(egressPolicy: .dittoRelay),
            relay: relay
        )
        try bridge.start()
        defer { bridge.stop() }

        let responseFrame = buildIPv4TCPFrame(
            dstIP: "198.18.0.10",
            dstPort: 54321,
            srcIP: "1.1.1.1",
            srcPort: 443
        )
        relay.enqueueInboundFrame(responseFrame)

        // Poll guestFileHandle for up to 2s and verify the exact inbound Ethernet frame arrives
        let guestFD = bridge.guestFileHandle.fileDescriptor
        var pfd = pollfd(fd: guestFD, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&pfd, 1, 2000)
        XCTAssertGreaterThan(ready, 0, "Expected inbound relay frame to arrive on guest socketpair")
        var rxBuf = [UInt8](repeating: 0, count: 2048)
        let rxBytes = Darwin.read(guestFD, &rxBuf, rxBuf.count)
        XCTAssertEqual(rxBytes, responseFrame.count)
        XCTAssertEqual(Data(rxBuf[0..<max(0, rxBytes)]), responseFrame)
        XCTAssertEqual(bridge.stats.inboundFrames, 1)

        // 3. runSandboxed drains >128 KiB stdout concurrently without pipe-buffer deadlock or false timeout
        if FileManager.default.isExecutableFile(atPath: WorkerSandbox.sandboxExecPath) {
            let scopedLeaseRoot = tempDir.appendingPathComponent("large-out-leases", isDirectory: true)
            try FileManager.default.createDirectory(at: scopedLeaseRoot, withIntermediateDirectories: true)
            let profile = try WorkerSandbox.generateSeatbeltProfile(
                config: WorkerSandboxConfig(
                    leaseDataRoot: scopedLeaseRoot.path,
                    workerBinaryPath: "/bin/sh"
                )
            )
            // Emit 160 KiB (> default 64 KiB macOS pipe buffer)
            let res = try WorkerSandbox.runSandboxed(
                profileContent: profile,
                executablePath: "/bin/sh",
                arguments: ["-c", "dd if=/dev/zero bs=1024 count=160 2>/dev/null | tr '\\0' 'A'"],
                timeoutSeconds: 5.0
            )
            XCTAssertEqual(res.exitCode, 0, "Large sandboxed stdout should not time out: \(res.output.prefix(200))")
            XCTAssertEqual(res.output.count, 160 * 1024)
        }

        // 4. Unreadable subdirectory inside a workspace fails closed (UInt64.max) rather than counting as 0
        let unreadableWorkspace = tempDir.appendingPathComponent("unreadable-ws", isDirectory: true)
        let lockedSubdir = unreadableWorkspace.appendingPathComponent("secret-sub", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedSubdir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 4096).write(to: lockedSubdir.appendingPathComponent("blob.bin"))
        XCTAssertEqual(Darwin.chmod(lockedSubdir.path, 0o000), 0)
        defer { _ = Darwin.chmod(lockedSubdir.path, 0o700) }
        if geteuid() != 0 {
            XCTAssertEqual(APFSCloneManager.workspaceDiskUsageBytes(at: unreadableWorkspace), UInt64.max)
        }

        // 5. A failing VM teardown on one over-quota lease must not abort quota eviction for later leases
        actor SelectiveFailStopDriver: MacOSVMDriver {
            nonisolated let driverName = "SelectiveFailStopDriver"
            var running: Set<UUID> = []
            var failStopID: UUID?

            nonisolated func checkHostSupport() throws {}
            func setFailStop(_ id: UUID) { failStopID = id }
            func startVM(_ instance: VMInstance) async throws { running.insert(instance.id) }
            func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
                if id == failStopID {
                    throw MacOSVMError.driverError("simulated stop failure")
                }
                running.remove(id)
            }
            func isRunning(id: UUID) async -> Bool { running.contains(id) }
            func metrics(for id: UUID) async -> VMResourceMetrics? { nil }
        }

        let quotaDriver = SelectiveFailStopDriver()
        let quotaRoot = tempDir.appendingPathComponent("vms-multi-quota", isDirectory: true)
        let vmManager = MacOSVMManager(
            driver: quotaDriver,
            cloneManager: APFSCloneManager(rootDirectory: quotaRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attest = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest-multi-quota", isDirectory: true),
            forceSoftwareFallback: true
        )
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attest,
            guardrails: HostGuardrailPolicy(maxDiskBytesPerVM: 32 * 1_073_741_824)
        )
        let quota = VMQuota(vcpus: 2, memoryBytes: 2 * 1_073_741_824, diskBytes: 16 * 1_073_741_824)
        let (leaseA, _) = try await leaseManager.requestLease(
            ComputeLeaseRequest(
                tenantID: "t-a",
                vmProfile: VMProfile(name: "quota-a", baseImagePath: baseImageURL.path, quota: quota, securityPolicy: .strictMultiTenant)
            )
        )
        let (leaseB, _) = try await leaseManager.requestLease(
            ComputeLeaseRequest(
                tenantID: "t-b",
                vmProfile: VMProfile(name: "quota-b", baseImagePath: baseImageURL.path, quota: quota, securityPolicy: .strictMultiTenant)
            )
        )
        XCTAssertEqual(leaseA.status, .active)
        XCTAssertEqual(leaseB.status, .active)

        let vmA = await vmManager.vm(id: leaseA.vmID!)!
        let vmB = await vmManager.vm(id: leaseB.vmID!)!
        try Data(repeating: 0xEE, count: 128 * 1024).write(to: URL(fileURLWithPath: vmA.workspaceDirectory).appendingPathComponent("bloat.bin"))
        try Data(repeating: 0xEE, count: 128 * 1024).write(to: URL(fileURLWithPath: vmB.workspaceDirectory).appendingPathComponent("bloat.bin"))

        // Force vmA teardown to throw, and verify leaseB is STILL evicted cleanly AND leaseA failure is surfaced
        await quotaDriver.setFailStop(vmA.id)
        let receipts = try await leaseManager.enforceActiveDiskQuotas(maxDiskBytesOverride: 32 * 1024)
        XCTAssertEqual(receipts.count, 2)
        let receiptByLease = Dictionary(uniqueKeysWithValues: receipts.map { ($0.payload.leaseId, $0) })
        XCTAssertEqual(receiptByLease[leaseB.leaseID]?.payload.status, .terminated)
        XCTAssertEqual(receiptByLease[leaseA.leaseID]?.payload.status, .draining)
        XCTAssertTrue(receiptByLease[leaseA.leaseID]?.payload.terminationReason?.contains("disk-quota-exceeded") == true)
        XCTAssertTrue(receiptByLease[leaseA.leaseID]?.payload.terminationReason?.contains("teardown-failed") == true)

        // 6. If BOTH VM teardown AND receipt signing fail for one over-quota lease, enforcement MUST
        // still evict subsequent over-quota leases AND propagate the receipt-signing error.
        let (leaseC, _) = try await leaseManager.requestLease(
            ComputeLeaseRequest(
                tenantID: "t-c",
                vmProfile: VMProfile(name: "quota-c", baseImagePath: baseImageURL.path, quota: quota, securityPolicy: .strictMultiTenant)
            )
        )
        XCTAssertEqual(leaseC.status, .active)
        let vmC = await vmManager.vm(id: leaseC.vmID!)!
        try Data(repeating: 0xDD, count: 128 * 1024).write(to: URL(fileURLWithPath: vmC.workspaceDirectory).appendingPathComponent("bloat.bin"))

        struct SimulatedSigningError: Error {}
        let failingLeaseID = leaseA.leaseID
        await leaseManager.setReceiptSignerOverride { lease, issuedAt in
            if lease.leaseID == failingLeaseID {
                throw SimulatedSigningError()
            }
            return LeaseReceipt(
                payload: LeaseReceiptPayload(
                    schemaVersion: LeaseReceiptPayload.currentSchemaVersion,
                    nodeId: "node-test",
                    leaseId: lease.leaseID,
                    tenantId: lease.tenantID,
                    workloadType: lease.workloadType,
                    vmId: lease.vmID,
                    status: lease.status,
                    admittedAt: lease.admittedAt,
                    expiresAt: lease.expiresAt,
                    completedAt: lease.completedAt,
                    terminationReason: lease.terminationReason,
                    rejectionReasons: lease.rejectionReasons,
                    keyBacking: .softwareFallback,
                    securityTier: .tier1Standard,
                    devOverride: false,
                    issuedAt: issuedAt
                ),
                publicKeyBase64: "test-pub",
                signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
                signatureBase64: "test-sig"
            )
        }
        do {
            _ = try await leaseManager.enforceActiveDiskQuotas(maxDiskBytesOverride: 32 * 1024)
            XCTFail("Expected enforceActiveDiskQuotas to propagate receipt-signing error for failed teardown")
        } catch is SimulatedSigningError {
            // Expected — and verify leaseC was STILL evicted cleanly!
            let updatedC = await leaseManager.lease(id: leaseC.leaseID)
            XCTAssertEqual(updatedC?.status, .terminated, "Receipt signing error on leaseA must not skip leaseC eviction")
        }
        await leaseManager.setReceiptSignerOverride(nil)
    }

    func testRound2ReviewFixesFragmentedRelayFramesFailedGuestWriteAndSandboxDescendantEOF() throws {
        // 1. DittoEgressRelayClient preserves partial frames arriving across >250ms SO_RCVTIMEO intervals
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { Darwin.close(listenFD) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 1), 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let getsockRC = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(listenFD, sa, &boundLen)
            }
        }
        XCTAssertEqual(getsockRC, 0)
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let frame1 = buildIPv4TCPFrame(dstIP: "198.18.0.10", dstPort: 44444, srcIP: "1.1.1.1", srcPort: 443)
        let frame2 = buildIPv4TCPFrame(dstIP: "198.18.0.10", dstPort: 55555, srcIP: "8.8.8.8", srcPort: 443)

        @Sendable func encodeFrame(_ payload: Data) -> Data {
            var header = Data(count: 4)
            let n = UInt32(payload.count)
            header[0] = UInt8((n >> 24) & 0xFF)
            header[1] = UInt8((n >> 16) & 0xFF)
            header[2] = UInt8((n >> 8) & 0xFF)
            header[3] = UInt8(n & 0xFF)
            return header + payload
        }

        let serverGroup = DispatchGroup()
        serverGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { serverGroup.leave() }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }

            func writeAll(_ bytes: Data) {
                bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < raw.count {
                        let w = Darwin.write(clientFD, base.advanced(by: sent), raw.count - sent)
                        if w <= 0 { return }
                        sent += w
                    }
                }
            }

            // Deliver frame1 split across >250ms delays (mid-header and mid-body)
            let wire1 = encodeFrame(frame1)
            writeAll(wire1.prefix(2))
            Thread.sleep(forTimeInterval: 0.35)
            writeAll(wire1.dropFirst(2).prefix(12))
            Thread.sleep(forTimeInterval: 0.35)
            writeAll(wire1.dropFirst(14))

            // Immediately follow with frame2 to confirm the stream stayed framed and connected
            writeAll(encodeFrame(frame2))
            Thread.sleep(forTimeInterval: 0.2)
        }

        let relayClient = DittoEgressRelayClient(endpoint: "127.0.0.1:\(port)")
        try relayClient.connect(timeoutSeconds: 2)
        defer { relayClient.disconnect() }

        var received1: Data?
        for _ in 0..<10 where received1 == nil {
            received1 = relayClient.receiveFrame()
        }
        XCTAssertEqual(received1, frame1, "Mid-frame SO_RCVTIMEO pause must not drop or disconnect the relay")
        XCTAssertTrue(relayClient.isConnected)

        var received2: Data?
        for _ in 0..<10 where received2 == nil {
            received2 = relayClient.receiveFrame()
        }
        XCTAssertEqual(received2, frame2)
        XCTAssertTrue(relayClient.isConnected)
        _ = serverGroup.wait(timeout: .now() + 2.0)

        // 2. deliverInboundRelayFrame must not increment inboundFrames when the guest socket fails
        let mockRelay = MockEgressRelayTransport(endpoint: "egress.ditto.network:443", isConnected: true)
        let bridge = try UserspaceNetworkBridge(
            config: UserspaceNetworkBridgeConfig(egressPolicy: .dittoRelay),
            relay: mockRelay
        )
        try bridge.start()
        defer { bridge.stop() }

        try bridge.guestFileHandle.close()
        let delivered = bridge.deliverInboundRelayFrame(frame1)
        XCTAssertFalse(delivered, "Delivery must return false when guest socketpair end is closed")
        XCTAssertEqual(bridge.stats.inboundFrames, 0, "Failed guest write must not increment inboundFrames")

        // 3. runSandboxed reports incomplete output when a descendant holds stdout open past EOF wait,
        // and enforces timeout cleanly without relying on Foundation.Process PID reuse races
        if FileManager.default.isExecutableFile(atPath: WorkerSandbox.sandboxExecPath) {
            let scopedLeaseRoot = tempDir.appendingPathComponent("descendant-eof-leases", isDirectory: true)
            try FileManager.default.createDirectory(at: scopedLeaseRoot, withIntermediateDirectories: true)
            let profile = try WorkerSandbox.generateSeatbeltProfile(
                config: WorkerSandboxConfig(
                    leaseDataRoot: scopedLeaseRoot.path,
                    workerBinaryPath: "/bin/sh"
                )
            )

            let pidFile = scopedLeaseRoot.appendingPathComponent("descendant.pid")
            let incomplete = try WorkerSandbox.runSandboxed(
                profileContent: profile,
                executablePath: "/bin/sh",
                arguments: ["-c", "echo partial-ok; (sleep 30) & echo $! > \"\(pidFile.path)\""],
                timeoutSeconds: 5.0,
                eofWaitSeconds: 0.35
            )
            XCTAssertEqual(incomplete.exitCode, -1, "Descendant holding pipe open must report incomplete output")
            XCTAssertTrue(incomplete.output.contains("incomplete"), "Got: \(incomplete.output)")
            XCTAssertTrue(incomplete.output.contains("partial-ok"), "Got: \(incomplete.output)")
            if let pidText = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let descendantPID = pid_t(pidText) {
                // Give the kernel a brief window to finish SIGKILL teardown of the process group
                var alive = true
                for _ in 0..<20 {
                    if Darwin.kill(descendantPID, 0) != 0 && errno == ESRCH {
                        alive = false
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                XCTAssertFalse(alive, "Descendant PID \(descendantPID) must be killed when pipe EOF times out")
            }

            let timedOut = try WorkerSandbox.runSandboxed(
                profileContent: profile,
                executablePath: "/bin/sh",
                arguments: ["-c", "sleep 5"],
                timeoutSeconds: 0.25,
                eofWaitSeconds: 0.5
            )
            XCTAssertEqual(timedOut.exitCode, -1)
            XCTAssertTrue(timedOut.output.contains("timed out"), "Got: \(timedOut.output)")
        }

        // 4. Slow-trickle relay peer sending 1 byte every 80ms (<250ms SO_RCVTIMEO) must still hit
        // the monotonic total frame assembly deadline and disconnect instead of holding readLock forever.
        let trickleListenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(trickleListenFD, 0)
        defer { Darwin.close(trickleListenFD) }
        var trickleReuse: Int32 = 1
        _ = Darwin.setsockopt(trickleListenFD, SOL_SOCKET, SO_REUSEADDR, &trickleReuse, socklen_t(MemoryLayout<Int32>.size))
        var trickleAddr = sockaddr_in()
        trickleAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        trickleAddr.sin_family = sa_family_t(AF_INET)
        trickleAddr.sin_port = 0
        trickleAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let tBind = withUnsafePointer(to: &trickleAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(trickleListenFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(tBind, 0)
        XCTAssertEqual(Darwin.listen(trickleListenFD, 1), 0)
        var tBound = sockaddr_in()
        var tLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &tBound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(trickleListenFD, sa, &tLen)
            }
        }
        let tricklePort = UInt16(bigEndian: tBound.sin_port)

        let trickleGroup = DispatchGroup()
        trickleGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { trickleGroup.leave() }
            let fd = Darwin.accept(trickleListenFD, nil, nil)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            // Claim a 64-byte frame, then trickle 1 byte every 80ms (faster than 250ms SO_RCVTIMEO)
            var header: [UInt8] = [0, 0, 0, 64]
            _ = Darwin.write(fd, &header, 4)
            var byte: UInt8 = 0xAA
            for _ in 0..<25 {
                Thread.sleep(forTimeInterval: 0.08)
                if Darwin.write(fd, &byte, 1) <= 0 { break }
            }
        }

        let trickleClient = DittoEgressRelayClient(endpoint: "127.0.0.1:\(tricklePort)", frameAssemblyTimeoutSeconds: 0.5)
        try trickleClient.connect(timeoutSeconds: 2)
        defer { trickleClient.disconnect() }

        let startUptime = ProcessInfo.processInfo.systemUptime
        let trickledFrame = trickleClient.receiveFrame()
        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
        XCTAssertNil(trickledFrame, "Slow-trickle incomplete frame must fail once monotonic assembly deadline expires")
        XCTAssertFalse(trickleClient.isConnected, "Client must disconnect after exceeding monotonic frame assembly deadline")
        XCTAssertLessThan(elapsed, 2.0, "Trickle peer must not stall receiveFrame beyond assembly deadline")
        _ = trickleGroup.wait(timeout: .now() + 2.5)
    }

    func testSeatbeltProfileCompilesWithIPLiteralAndLoopbackEndpoints() throws {
        let scopedLeaseRoot = tempDir.appendingPathComponent("ip-literal-seatbelt-leases", isDirectory: true)
        try FileManager.default.createDirectory(at: scopedLeaseRoot, withIntermediateDirectories: true)

        let profile = try WorkerSandbox.generateSeatbeltProfile(
            config: WorkerSandboxConfig(
                leaseDataRoot: scopedLeaseRoot.path,
                egressRelayEndpoint: "3.93.179.37:8443",
                controlPlaneEndpoint: "127.0.0.1:8080",
                workerBinaryPath: "/usr/bin/true"
            )
        )

        // Exact endpoints preserved in comments while SBPL uses only Seatbelt-legal `*` / `localhost`
        // (macOS sandbox-exec rejects IP literals and arbitrary hostnames with exit 65).
        XCTAssertTrue(profile.contains(";; Ditto Egress Relay (3.93.179.37:8443)"))
        XCTAssertTrue(profile.contains("(allow network-outbound (remote tcp \"*:8443\"))"))
        XCTAssertTrue(profile.contains(";; Ditto Control Plane HTTPS (127.0.0.1:8080)"))
        XCTAssertTrue(profile.contains("(allow network-outbound (remote tcp \"localhost:8080\"))"))
        XCTAssertFalse(profile.contains("(remote tcp \"3.93.179.37:8443\")"))
        XCTAssertFalse(profile.contains("(remote tcp \"127.0.0.1:8080\")"))

        // Companion UID-scoped pf egress anchor enforces exact destination host/IP + port pinning
        let bundle = try WorkerSandbox.generateDaemonBundle(
            config: WorkerSandboxConfig(
                leaseDataRoot: scopedLeaseRoot.path,
                serviceUser: "_dittocompute",
                egressRelayEndpoint: "3.93.179.37:8443",
                controlPlaneEndpoint: "127.0.0.1:8080",
                workerBinaryPath: "/usr/bin/true"
            )
        )
        XCTAssertTrue(bundle.pfEgressRules.contains("pass out quick proto tcp from any to 3.93.179.37 port 8443 user _dittocompute"))
        XCTAssertTrue(bundle.pfEgressRules.contains("pass out quick proto tcp from any to 127.0.0.1 port 8080 user _dittocompute"))
        XCTAssertTrue(bundle.pfEgressRules.contains("block drop out quick proto { tcp udp } user _dittocompute"))
        XCTAssertTrue(bundle.setupScript.contains("/sbin/pfctl -a \"${PF_ANCHOR_NAME}\" -f \"${PF_ANCHOR_PATH}\""))

        // IPv6 loopback literal also normalizes to Seatbelt `localhost:<port>`
        let ipv6Profile = try WorkerSandbox.generateSeatbeltProfile(
            config: WorkerSandboxConfig(
                leaseDataRoot: scopedLeaseRoot.path,
                egressRelayEndpoint: "[::1]:9443",
                controlPlaneEndpoint: "localhost:8081",
                workerBinaryPath: "/usr/bin/true"
            )
        )
        XCTAssertTrue(ipv6Profile.contains("(allow network-outbound (remote tcp \"localhost:9443\"))"))
        XCTAssertTrue(ipv6Profile.contains("(allow network-outbound (remote tcp \"localhost:8081\"))"))

        // Verify live macOS /usr/bin/sandbox-exec compiles and executes both profiles cleanly (not exit 65)
        if FileManager.default.isExecutableFile(atPath: WorkerSandbox.sandboxExecPath) {
            let res = try WorkerSandbox.runSandboxed(
                profileContent: profile,
                executablePath: "/usr/bin/true",
                timeoutSeconds: 5.0
            )
            XCTAssertEqual(res.exitCode, 0, "Seatbelt must compile IP-literal/loopback profile cleanly: \(res.output)")

            let res6 = try WorkerSandbox.runSandboxed(
                profileContent: ipv6Profile,
                executablePath: "/usr/bin/true",
                timeoutSeconds: 5.0
            )
            XCTAssertEqual(res6.exitCode, 0, "Seatbelt must compile IPv6 loopback profile cleanly: \(res6.output)")
        }
    }

    func testKernelNativeSSVVerificationInsideStrictSeatbeltSandbox() throws {
        // 1. Unit tests for fail-closed evaluateSSV() combiner
        let sandboxedKernelOK = HostSecurityVerifier.evaluateSSV(
            csrutilExitCode: 1,
            csrutilOutput: "csrutil: No macOS installations found",
            kernelCSRConfig: 0x0,
            kernelVolumeSealed: true,
            isReadOnlyAPFS: true,
            isReadOnlyAPFSSnapshot: true,
            sealedFlagInMount: false,
            readOnlyAPFSInMount: false,
            rootSource: "/dev/disk3s1s1"
        )
        XCTAssertTrue(sandboxedKernelOK.authenticatedRootEnabled)
        XCTAssertTrue(sandboxedKernelOK.rootMountedFromSealedSnapshot)
        XCTAssertEqual(sandboxedKernelOK.statusOutput, "kernel-verified(VOL_CAP_FMT_SEALED+MNT_SNAPSHOT+csr=0x0)")

        // Fail closed when csrutil explicitly reports disabled, even if kernel flags look sealed
        let csrutilDisabled = HostSecurityVerifier.evaluateSSV(
            csrutilExitCode: 0,
            csrutilOutput: "Authenticated Root status: disabled",
            kernelCSRConfig: 0x0,
            kernelVolumeSealed: true,
            isReadOnlyAPFS: true,
            isReadOnlyAPFSSnapshot: true,
            sealedFlagInMount: true,
            readOnlyAPFSInMount: true,
            rootSource: "/dev/disk3s1s1"
        )
        XCTAssertFalse(csrutilDisabled.authenticatedRootEnabled)
        XCTAssertFalse(csrutilDisabled.rootMountedFromSealedSnapshot)

        // Fail closed when kernel CSR_ALLOW_UNAUTHENTICATED_ROOT (0x0800) bit is set
        let csrUnauthBitSet = HostSecurityVerifier.evaluateSSV(
            csrutilExitCode: 1,
            csrutilOutput: "",
            kernelCSRConfig: 0x0800,
            kernelVolumeSealed: true,
            isReadOnlyAPFS: true,
            isReadOnlyAPFSSnapshot: true,
            sealedFlagInMount: false,
            readOnlyAPFSInMount: false,
            rootSource: "/dev/disk3s1s1"
        )
        XCTAssertFalse(csrUnauthBitSet.authenticatedRootEnabled)
        XCTAssertFalse(csrUnauthBitSet.rootMountedFromSealedSnapshot)

        // Fail closed when volume is not sealed or not a snapshot and csrutil is unavailable
        let notSealed = HostSecurityVerifier.evaluateSSV(
            csrutilExitCode: 1,
            csrutilOutput: "",
            kernelCSRConfig: 0x0,
            kernelVolumeSealed: false,
            isReadOnlyAPFS: true,
            isReadOnlyAPFSSnapshot: true,
            sealedFlagInMount: false,
            readOnlyAPFSInMount: false,
            rootSource: "/dev/disk3s1"
        )
        XCTAssertFalse(notSealed.authenticatedRootEnabled)
        XCTAssertFalse(notSealed.rootMountedFromSealedSnapshot)

        let missingKernelCSR = HostSecurityVerifier.evaluateSSV(
            csrutilExitCode: 1,
            csrutilOutput: "",
            kernelCSRConfig: nil,
            kernelVolumeSealed: true,
            isReadOnlyAPFS: true,
            isReadOnlyAPFSSnapshot: true,
            sealedFlagInMount: false,
            readOnlyAPFSInMount: false,
            rootSource: "/dev/disk3s1s1"
        )
        XCTAssertFalse(missingKernelCSR.authenticatedRootEnabled)

        // 2. Live /usr/bin/sandbox-exec verification running real `mac-runner security-check --json`
        // inside the unmodified strict WorkerSandbox.generateSeatbeltProfile.
        guard FileManager.default.isExecutableFile(atPath: WorkerSandbox.sandboxExecPath) else {
            return
        }

        // Locate the built mac-runner executable next to the xctest bundle
        let bundleDir = Bundle.allBundles
            .first { $0.bundlePath.hasSuffix(".xctest") }?
            .bundleURL.deletingLastPathComponent()
        let candidatePaths = [
            bundleDir?.appendingPathComponent("mac-runner").path,
            bundleDir?.deletingLastPathComponent().appendingPathComponent("mac-runner").path
        ].compactMap { $0 }

        guard let builtBinaryPath = candidatePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }

        // Copy binary into scoped lease root (outside /Users so unmodified Seatbelt denies /Users cleanly)
        let scopedLeaseRoot = tempDir.appendingPathComponent("live-ssv-sandbox-leases", isDirectory: true)
        try FileManager.default.createDirectory(at: scopedLeaseRoot, withIntermediateDirectories: true)
        let sandboxedBinaryURL = scopedLeaseRoot.appendingPathComponent("mac-runner")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: builtBinaryPath), to: sandboxedBinaryURL)
        _ = Darwin.chmod(sandboxedBinaryURL.path, 0o755)

        let profile = try WorkerSandbox.generateSeatbeltProfile(
            config: WorkerSandboxConfig(
                leaseDataRoot: scopedLeaseRoot.path,
                workerBinaryPath: sandboxedBinaryURL.path
            )
        )

        let hostSSV = HostSecurityVerifier.checkSSV()
        let res = try WorkerSandbox.runSandboxed(
            profileContent: profile,
            executablePath: sandboxedBinaryURL.path,
            arguments: ["security-check", "--json"],
            timeoutSeconds: 10.0
        )

        // security-check exits 0 when Tier 2 eligible or 1 when non-Tier-2 (e.g. ad-hoc debug build),
        // but always emits valid JSON posture to stdout.
        XCTAssertTrue(res.exitCode == 0 || res.exitCode == 1, "Unexpected exit code \(res.exitCode): \(res.output)")
        guard let jsonStart = res.output.firstIndex(of: "{"),
              let jsonEnd = res.output.lastIndex(of: "}") else {
            XCTFail("Expected JSON output from sandboxed security-check, got: \(res.output)")
            return
        }
        let jsonData = Data(res.output[jsonStart...jsonEnd].utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(SecurityCheckReport.self, from: jsonData)
        let posture = report.posture

        XCTAssertTrue(posture.seatbeltSandboxActive, "Sandboxed security-check must detect active Seatbelt confinement")
        XCTAssertEqual(
            posture.ssv.authenticatedRootEnabled,
            hostSSV.authenticatedRootEnabled,
            "Kernel-native SSV authenticatedRootEnabled inside Seatbelt must match host SSV (\(String(describing: posture.ssv.statusOutput)))"
        )
        XCTAssertEqual(
            posture.ssv.rootMountedFromSealedSnapshot,
            hostSSV.rootMountedFromSealedSnapshot,
            "Kernel-native SSV rootMountedFromSealedSnapshot inside Seatbelt must match host SSV"
        )
    }

    // MARK: - Helpers

    private func makeHealthyPosture(
        userspaceNetworkIsolated: Bool,
        egressRelayEnforced: Bool,
        egressPolicy: EgressPolicy,
        unprivilegedWorkerUser: Bool,
        seatbeltSandboxActive: Bool
    ) -> HostSecurityPosture {
        HostSecurityPosture.build(
            sip: SIPStatus(
                isEnabled: true,
                rawConfig: 0,
                relaxedFlags: [],
                csrutilOutput: "System Integrity Protection status: enabled.",
                source: "test"
            ),
            ssv: SSVStatus(
                authenticatedRootEnabled: true,
                rootMountedFromSealedSnapshot: true,
                rootMountSource: "/dev/disk3s1s1",
                statusOutput: "Authenticated Root status: enabled"
            ),
            bootSecurity: .fullSecurity,
            bootSecuritySource: "test",
            codeSignature: CodeSignaturePosture(
                isValid: true,
                isHardenedRuntime: true,
                hasGetTaskAllow: false,
                isAdHocSigned: false,
                teamIdentifier: "TEAM123456",
                signingIdentifier: "com.omniaura.mac-runner",
                binarySHA256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                executablePath: "/usr/local/bin/mac-runner",
                validationError: nil
            ),
            debuggerAttached: false,
            denyAttachResult: .enforced,
            mdm: .unenrolled,
            secureEnclaveAvailable: true,
            secureEnclaveKeyBacked: true,
            vmLockdownCompliant: true,
            userspaceNetworkIsolated: userspaceNetworkIsolated,
            egressRelayEnforced: egressRelayEnforced,
            egressPolicy: egressPolicy,
            unprivilegedWorkerUser: unprivilegedWorkerUser,
            seatbeltSandboxActive: seatbeltSandboxActive,
            expectedTeamID: "TEAM123456"
        )
    }

    private func makeSignedReport(posture: HostSecurityPosture, challenge: String) throws -> AttestationReport {
        let key = P256.Signing.PrivateKey()
        let pub = key.publicKey
        let pubData = pub.x963Representation
        let nodeHex = SHA256.hash(data: pubData).prefix(16).map { String(format: "%02x", $0) }.joined()
        let caps = HardwareProbeService.collectCapabilities()
        let payload = AttestationPayload(
            schemaVersion: AttestationPayload.currentSchemaVersion,
            nodeId: "node-\(nodeHex)",
            timestamp: Date(),
            challengeNonce: challenge,
            hardwareFingerprint: caps.hardwareFingerprint,
            capabilitiesDigest: try caps.canonicalDigest(),
            benchmarkDigest: nil,
            keyBacking: .secureEnclave,
            securityTier: posture.highestEligibleTier,
            tier2Eligible: posture.tier2Eligible,
            runnerBinarySHA256: posture.codeSignature.binarySHA256,
            blockingReasons: posture.blockingReasons,
            hostSecurityPosture: posture,
            devOverride: false
        )
        let sig = try key.signature(for: try payload.canonicalJSONData()).derRepresentation.base64EncodedString()
        return AttestationReport(
            payload: payload,
            publicKeyPEM: pub.pemRepresentation,
            publicKeyBase64: pubData.base64EncodedString(),
            signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
            signatureBase64: sig
        )
    }
}
