import Darwin
import Foundation
import Network
import Security

/// Detailed machine-readable reason why the userspace network bridge dropped an outbound guest frame.
enum UserspacePacketDropReason: String, Codable, Sendable, Equatable, Hashable {
    case malformedFrame = "malformed-frame"
    case unsupportedEtherType = "unsupported-ethertype"
    case unsupportedIPProtocol = "unsupported-ip-protocol"
    case fragmentedPacket = "fragmented-packet"
    case rfc1918 = "rfc1918"
    case cgnat = "cgnat"
    case loopback = "loopback"
    case linkLocalOrMetadata = "link-local-or-metadata"
    case ula = "ula"
    case multicast = "multicast"
    case broadcast = "broadcast"
    case unspecifiedAddress = "unspecified-address"
    case ipv4MappedIPv6 = "ipv4-mapped-ipv6"
    case nat64Prefix = "nat64-prefix"
    case mdns = "mdns"
    case localDiscoveryPort = "local-discovery-port"
    case smtpAbusePort = "smtp-abuse-port"
    case nonRelayDNSHijack = "non-relay-dns-hijack"
    case icmpNonEcho = "icmp-non-echo"
    case icmpFlood = "icmp-flood"
    case arpNonGateway = "arp-non-gateway"
    case relayUnconfigured = "relay-unconfigured"
    case relayDisconnected = "relay-disconnected"
    case directResidentialNotAuthorized = "direct-residential-not-authorized"
}

/// Decision returned by `UserspacePacketFilter` after parsing and evaluating a raw guest Ethernet frame.
enum UserspacePacketDecision: Sendable, Equatable {
    /// Permit outbound forwarding exclusively through the configured Ditto Egress Relay.
    case forwardToRelay(protocolSummary: String, destinationAddress: String, destinationPort: UInt16?)
    /// Respond locally inside userspace (e.g. virtual gateway ARP) without ever touching host LAN.
    case localARPReply(Data)
    /// Drop the frame immediately in userspace before it can leave the VM boundary.
    case drop(UserspacePacketDropReason)

    var isForwarded: Bool {
        if case .forwardToRelay = self { return true }
        return false
    }

    var dropReason: UserspacePacketDropReason? {
        if case .drop(let reason) = self { return reason }
        return nil
    }
}

/// Configuration for the userspace packet filter & virtual gateway.
struct UserspaceNetworkBridgeConfig: Codable, Sendable, Equatable {
    /// Virtual gateway MAC advertised to the guest over the `VZFileHandleNetworkDeviceAttachment` socketpair.
    var gatewayMAC: [UInt8]
    /// Virtual gateway IPv4 address (within RFC 2544 benchmark space `198.18.0.1` so it never collides with RFC1918).
    var gatewayIPv4: String
    /// Allowed DNS server IPs reachable over TCP/UDP 53 and 853 via the Ditto Egress Relay.
    var allowedRelayDNSServers: Set<String>
    /// Maximum ICMP / ICMPv6 echo requests permitted per second before flood dropping.
    var maxICMPEchoPerSecond: Int
    /// Maximum Ethernet frame payload size (MTU + Ethernet header).
    var maxFrameBytes: Int
    /// Wire-level egress routing policy (`ditto_relay` default; `direct_residential` fail-closed rejected today).
    var egressPolicy: EgressPolicy

    static let defaultGatewayMAC: [UInt8] = [0x02, 0xD1, 0x77, 0x00, 0x00, 0x01]
    static let defaultGatewayIPv4 = "198.18.0.1"
    static let defaultRelayDNSServers: Set<String> = ["1.1.1.1", "9.9.9.9"]

    init(
        gatewayMAC: [UInt8] = UserspaceNetworkBridgeConfig.defaultGatewayMAC,
        gatewayIPv4: String = UserspaceNetworkBridgeConfig.defaultGatewayIPv4,
        allowedRelayDNSServers: Set<String> = UserspaceNetworkBridgeConfig.defaultRelayDNSServers,
        maxICMPEchoPerSecond: Int = 5,
        maxFrameBytes: Int = 65_536,
        egressPolicy: EgressPolicy = .dittoRelay
    ) {
        self.gatewayMAC = gatewayMAC.count == 6 ? gatewayMAC : Self.defaultGatewayMAC
        self.gatewayIPv4 = gatewayIPv4
        self.allowedRelayDNSServers = allowedRelayDNSServers
        self.maxICMPEchoPerSecond = max(1, maxICMPEchoPerSecond)
        self.maxFrameBytes = max(1518, maxFrameBytes)
        self.egressPolicy = egressPolicy
    }

    static func from(
        tunnelConfig: EgressTunnelConfig,
        egressPolicy: EgressPolicy = .dittoRelay
    ) -> UserspaceNetworkBridgeConfig {
        let dns = tunnelConfig.dnsServers.isEmpty ? defaultRelayDNSServers : Set(tunnelConfig.dnsServers)
        return UserspaceNetworkBridgeConfig(allowedRelayDNSServers: dns, egressPolicy: egressPolicy)
    }
}

/// Zero-privilege userspace Ethernet/ARP/IPv4/IPv6/TCP/UDP/ICMP/DNS packet filter.
///
/// Enforces a hard deny-list BEFORE any frame can leave the guest VM boundary:
/// - Drops ALL RFC1918 (`10/8`, `172.16/12`, `192.168/16`), CGNAT (`100.64/10`), loopback (`127/8`, `::1`),
///   link-local & cloud metadata (`169.254/16`, `fe80::/10`), ULA (`fc00::/7`), multicast/mDNS
///   (`224/4`, `ff00::/8`, UDP `5353`), broadcast (`255.255.255.255`), IPv4-mapped IPv6 (`::ffff:0:0/96`),
///   and NAT64 prefixes (`64:ff9b::/96`, `64:ff9b:1::/48`).
/// - Drops SMTP abuse ports (`25`, `465`, `587`), local discovery ports (`5353`, `5355`, `1900`, `137`, `138`),
///   non-relay DNS (`53`, `853` to non-allowlisted servers), non-echo ICMP, ICMP floods, and fragmented packets.
final class UserspacePacketFilter: @unchecked Sendable {
    static let smtpAbusePorts: Set<UInt16> = [25, 465, 587]
    static let localDiscoveryUDPPorts: Set<UInt16> = [137, 138, 1900, 5353, 5355]
    static let dnsPorts: Set<UInt16> = [53, 853]

    let config: UserspaceNetworkBridgeConfig
    private let gatewayIPv4UInt32: UInt32
    private let allowedDNSIPv4: Set<UInt32>
    private let allowedDNSIPv6: Set<Data>

    private let rateLock = NSLock()
    private var icmpWindowStart: TimeInterval = 0
    private var icmpWindowCount: Int = 0

    init(config: UserspaceNetworkBridgeConfig = UserspaceNetworkBridgeConfig()) {
        self.config = config
        self.gatewayIPv4UInt32 = Self.parseIPv4(config.gatewayIPv4) ?? 0xC612_0001
        var v4DNS: Set<UInt32> = []
        var v6DNS: Set<Data> = []
        for server in config.allowedRelayDNSServers {
            if let v4 = Self.parseIPv4(server) {
                v4DNS.insert(v4)
            } else if let v6 = Self.parseIPv6(server) {
                v6DNS.insert(v6)
            }
        }
        self.allowedDNSIPv4 = v4DNS
        self.allowedDNSIPv6 = v6DNS
    }

    /// Evaluates a raw Ethernet II frame emitted by the guest VM.
    func evaluate(frame: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UserspacePacketDecision {
        // Ethernet II header is at least 14 bytes (6 dst MAC + 6 src MAC + 2 EtherType)
        guard frame.count >= 14, frame.count <= config.maxFrameBytes else {
            return .drop(.malformedFrame)
        }

        let bytes = Array(frame)
        var offset = 12
        var etherType = Self.readUInt16BE(bytes, at: offset)
        offset += 2

        // Unwrap up to 2 802.1Q / 802.1ad VLAN tags so attackers cannot hide private traffic inside VLAN tags.
        var vlanTags = 0
        while etherType == 0x8100 || etherType == 0x88A8 {
            vlanTags += 1
            guard vlanTags <= 2, bytes.count >= offset + 4 else {
                return .drop(.malformedFrame)
            }
            etherType = Self.readUInt16BE(bytes, at: offset + 2)
            offset += 4
        }

        let dstMAC = Array(bytes[0..<6])
        let srcMAC = Array(bytes[6..<12])

        switch etherType {
        case 0x0806: // ARP
            return evaluateARP(bytes: bytes, offset: offset, srcMAC: srcMAC)

        case 0x0800: // IPv4
            // Ethernet broadcast MAC (ff:ff:ff:ff:ff:ff) or IPv4 multicast MAC (01:00:5e:...)
            if Self.isBroadcastMAC(dstMAC) {
                return .drop(.broadcast)
            }
            if Self.isMulticastMAC(dstMAC) {
                return .drop(.multicast)
            }
            return evaluateIPv4(bytes: bytes, offset: offset, now: now)

        case 0x86DD: // IPv6
            if Self.isBroadcastMAC(dstMAC) {
                return .drop(.broadcast)
            }
            if Self.isMulticastMAC(dstMAC) {
                return .drop(.multicast)
            }
            return evaluateIPv6(bytes: bytes, offset: offset, now: now)

        default:
            return .drop(.unsupportedEtherType)
        }
    }

    // MARK: - ARP (Virtual Gateway Only — Never Bridged to Host LAN)

    private func evaluateARP(bytes: [UInt8], offset: Int, srcMAC: [UInt8]) -> UserspacePacketDecision {
        // Standard Ethernet/IPv4 ARP packet is 28 bytes
        guard bytes.count >= offset + 28 else {
            return .drop(.malformedFrame)
        }
        let htype = Self.readUInt16BE(bytes, at: offset)
        let ptype = Self.readUInt16BE(bytes, at: offset + 2)
        let hlen = bytes[offset + 4]
        let plen = bytes[offset + 5]
        let oper = Self.readUInt16BE(bytes, at: offset + 6)
        guard htype == 1, ptype == 0x0800, hlen == 6, plen == 4 else {
            return .drop(.malformedFrame)
        }

        let targetIP = Self.readUInt32BE(bytes, at: offset + 24)
        guard oper == 1, targetIP == gatewayIPv4UInt32 else {
            return .drop(.arpNonGateway)
        }

        // Synthesize a local userspace ARP reply for our virtual gateway MAC.
        var reply = [UInt8](repeating: 0, count: 42)
        // Ethernet header: dst = guest srcMAC, src = gatewayMAC, type = ARP (0x0806)
        for i in 0..<6 {
            reply[i] = srcMAC[i]
            reply[6 + i] = config.gatewayMAC[i]
        }
        reply[12] = 0x08
        reply[13] = 0x06
        // ARP header
        reply[14] = 0x00; reply[15] = 0x01 // HTYPE = Ethernet
        reply[16] = 0x08; reply[17] = 0x00 // PTYPE = IPv4
        reply[18] = 6; reply[19] = 4
        reply[20] = 0x00; reply[21] = 0x02 // OPER = Reply
        // Sender MAC = gatewayMAC, Sender IP = gatewayIPv4
        for i in 0..<6 { reply[22 + i] = config.gatewayMAC[i] }
        reply[28] = UInt8((gatewayIPv4UInt32 >> 24) & 0xFF)
        reply[29] = UInt8((gatewayIPv4UInt32 >> 16) & 0xFF)
        reply[30] = UInt8((gatewayIPv4UInt32 >> 8) & 0xFF)
        reply[31] = UInt8(gatewayIPv4UInt32 & 0xFF)
        // Target MAC = guest sender MAC, Target IP = guest sender IP
        for i in 0..<6 { reply[32 + i] = bytes[offset + 8 + i] }
        for i in 0..<4 { reply[38 + i] = bytes[offset + 14 + i] }
        return .localARPReply(Data(reply))
    }

    // MARK: - IPv4 Hard Deny-List & L4 Inspection

    private func evaluateIPv4(bytes: [UInt8], offset: Int, now: TimeInterval) -> UserspacePacketDecision {
        guard bytes.count >= offset + 20 else {
            return .drop(.malformedFrame)
        }
        let versionIHL = bytes[offset]
        let version = versionIHL >> 4
        let ihl = Int(versionIHL & 0x0F) * 4
        guard version == 4, ihl >= 20, bytes.count >= offset + ihl else {
            return .drop(.malformedFrame)
        }
        let totalLength = Int(Self.readUInt16BE(bytes, at: offset + 2))
        guard totalLength >= ihl, bytes.count >= offset + totalLength else {
            return .drop(.malformedFrame)
        }

        // Fail-closed on fragmented IPv4 packets (MF flag or non-zero fragment offset)
        // so attackers cannot bypass port/protocol checks with IP fragmentation.
        let flagsAndFragment = Self.readUInt16BE(bytes, at: offset + 6)
        let moreFragments = (flagsAndFragment & 0x2000) != 0
        let fragmentOffset = flagsAndFragment & 0x1FFF
        if moreFragments || fragmentOffset != 0 {
            return .drop(.fragmentedPacket)
        }

        let proto = bytes[offset + 9]
        let dstIP = Self.readUInt32BE(bytes, at: offset + 16)

        if let ipDrop = Self.classifyBlockedIPv4(dstIP) {
            return .drop(ipDrop)
        }

        let l4Offset = offset + ihl
        let l4Length = totalLength - ihl
        let dstString = Self.formatIPv4(dstIP)

        switch proto {
        case 6: // TCP
            guard l4Length >= 20 else { return .drop(.malformedFrame) }
            let dstPort = Self.readUInt16BE(bytes, at: l4Offset + 2)
            if Self.smtpAbusePorts.contains(dstPort) {
                return .drop(.smtpAbusePort)
            }
            if Self.dnsPorts.contains(dstPort) && !allowedDNSIPv4.contains(dstIP) {
                return .drop(.nonRelayDNSHijack)
            }
            return .forwardToRelay(protocolSummary: "ipv4/tcp", destinationAddress: dstString, destinationPort: dstPort)

        case 17: // UDP
            guard l4Length >= 8 else { return .drop(.malformedFrame) }
            let dstPort = Self.readUInt16BE(bytes, at: l4Offset + 2)
            if dstPort == 5353 {
                return .drop(.mdns)
            }
            if Self.localDiscoveryUDPPorts.contains(dstPort) {
                return .drop(.localDiscoveryPort)
            }
            if Self.dnsPorts.contains(dstPort) && !allowedDNSIPv4.contains(dstIP) {
                return .drop(.nonRelayDNSHijack)
            }
            return .forwardToRelay(protocolSummary: "ipv4/udp", destinationAddress: dstString, destinationPort: dstPort)

        case 1: // ICMP
            guard l4Length >= 8 else { return .drop(.malformedFrame) }
            let icmpType = bytes[l4Offset]
            let icmpCode = bytes[l4Offset + 1]
            // Only Echo Request (type 8, code 0) is permitted; all redirects/router/timestamp/raw ICMP are dropped.
            guard icmpType == 8 && icmpCode == 0 else {
                return .drop(.icmpNonEcho)
            }
            guard consumeICMPEchoQuota(now: now) else {
                return .drop(.icmpFlood)
            }
            return .forwardToRelay(protocolSummary: "ipv4/icmp-echo", destinationAddress: dstString, destinationPort: nil)

        default:
            return .drop(.unsupportedIPProtocol)
        }
    }

    // MARK: - IPv6 Hard Deny-List & L4 Inspection

    private func evaluateIPv6(bytes: [UInt8], offset: Int, now: TimeInterval) -> UserspacePacketDecision {
        guard bytes.count >= offset + 40 else {
            return .drop(.malformedFrame)
        }
        let version = bytes[offset] >> 4
        guard version == 6 else {
            return .drop(.malformedFrame)
        }
        let payloadLength = Int(Self.readUInt16BE(bytes, at: offset + 4))
        guard bytes.count >= offset + 40 + payloadLength else {
            return .drop(.malformedFrame)
        }

        let dstSlice = Array(bytes[(offset + 24)..<(offset + 40)])
        if let v6Drop = Self.classifyBlockedIPv6(dstSlice) {
            return .drop(v6Drop)
        }

        // Safely walk IPv6 extension headers (rejecting Fragment 44 and Routing 43).
        var nextHeader = bytes[offset + 6]
        var cursor = offset + 40
        let packetEnd = offset + 40 + payloadLength
        var extCount = 0

        while nextHeader == 0 || nextHeader == 43 || nextHeader == 44 || nextHeader == 60 {
            extCount += 1
            guard extCount <= 4 else { return .drop(.malformedFrame) }
            if nextHeader == 44 {
                return .drop(.fragmentedPacket)
            }
            if nextHeader == 43 {
                return .drop(.unsupportedIPProtocol)
            }
            guard cursor + 2 <= packetEnd else { return .drop(.malformedFrame) }
            let extLen = (Int(bytes[cursor + 1]) + 1) * 8
            guard cursor + extLen <= packetEnd else { return .drop(.malformedFrame) }
            nextHeader = bytes[cursor]
            cursor += extLen
        }

        let l4Length = packetEnd - cursor
        let dstData = Data(dstSlice)
        let dstString = Self.formatIPv6(dstSlice)

        switch nextHeader {
        case 6: // TCP
            guard l4Length >= 20 else { return .drop(.malformedFrame) }
            let dstPort = Self.readUInt16BE(bytes, at: cursor + 2)
            if Self.smtpAbusePorts.contains(dstPort) {
                return .drop(.smtpAbusePort)
            }
            if Self.dnsPorts.contains(dstPort) && !allowedDNSIPv6.contains(dstData) {
                return .drop(.nonRelayDNSHijack)
            }
            return .forwardToRelay(protocolSummary: "ipv6/tcp", destinationAddress: dstString, destinationPort: dstPort)

        case 17: // UDP
            guard l4Length >= 8 else { return .drop(.malformedFrame) }
            let dstPort = Self.readUInt16BE(bytes, at: cursor + 2)
            if dstPort == 5353 {
                return .drop(.mdns)
            }
            if Self.localDiscoveryUDPPorts.contains(dstPort) {
                return .drop(.localDiscoveryPort)
            }
            if Self.dnsPorts.contains(dstPort) && !allowedDNSIPv6.contains(dstData) {
                return .drop(.nonRelayDNSHijack)
            }
            return .forwardToRelay(protocolSummary: "ipv6/udp", destinationAddress: dstString, destinationPort: dstPort)

        case 58: // ICMPv6
            guard l4Length >= 8 else { return .drop(.malformedFrame) }
            let icmpType = bytes[cursor]
            let icmpCode = bytes[cursor + 1]
            // Only Echo Request (128, code 0) is permitted; NDP/RA/redirect/flood dropped.
            guard icmpType == 128 && icmpCode == 0 else {
                return .drop(.icmpNonEcho)
            }
            guard consumeICMPEchoQuota(now: now) else {
                return .drop(.icmpFlood)
            }
            return .forwardToRelay(protocolSummary: "ipv6/icmpv6-echo", destinationAddress: dstString, destinationPort: nil)

        default:
            return .drop(.unsupportedIPProtocol)
        }
    }

    // MARK: - Hard IPv4 / IPv6 Deny-List Classification

    static func classifyBlockedIPv4(_ ip: UInt32) -> UserspacePacketDropReason? {
        if ip == 0xFFFF_FFFF {
            return .broadcast
        }
        // 0.0.0.0/8 (unspecified / "this network")
        if (ip & 0xFF00_0000) == 0x0000_0000 {
            return .unspecifiedAddress
        }
        // 10.0.0.0/8 (RFC1918)
        if (ip & 0xFF00_0000) == 0x0A00_0000 {
            return .rfc1918
        }
        // 100.64.0.0/10 (RFC6598 CGNAT)
        if (ip & 0xFFC0_0000) == 0x6440_0000 {
            return .cgnat
        }
        // 127.0.0.0/8 (Loopback)
        if (ip & 0xFF00_0000) == 0x7F00_0000 {
            return .loopback
        }
        // 169.254.0.0/16 (Link-local / Cloud Metadata 169.254.169.254)
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 {
            return .linkLocalOrMetadata
        }
        // 172.16.0.0/12 (RFC1918)
        if (ip & 0xFFF0_0000) == 0xAC10_0000 {
            return .rfc1918
        }
        // 192.168.0.0/16 (RFC1918)
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 {
            return .rfc1918
        }
        // 224.0.0.251 (mDNS)
        if ip == 0xE000_00FB {
            return .mdns
        }
        // 224.0.0.0/4 (Multicast)
        if (ip & 0xF000_0000) == 0xE000_0000 {
            return .multicast
        }
        // 240.0.0.0/4 (Reserved / Broadcast class E)
        if (ip & 0xF000_0000) == 0xF000_0000 {
            return .broadcast
        }
        return nil
    }

    static func classifyBlockedIPv6(_ addr: [UInt8]) -> UserspacePacketDropReason? {
        guard addr.count == 16 else { return .malformedFrame }

        // ::/128 (unspecified)
        if addr.allSatisfy({ $0 == 0 }) {
            return .unspecifiedAddress
        }
        // ::1/128 (loopback)
        if addr[0..<15].allSatisfy({ $0 == 0 }) && addr[15] == 1 {
            return .loopback
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        if addr[0..<10].allSatisfy({ $0 == 0 }) && addr[10] == 0xFF && addr[11] == 0xFF {
            return .ipv4MappedIPv6
        }
        // 64:ff9b::/96 (NAT64 well-known prefix) and 64:ff9b:1::/48 (local-use NAT64)
        if addr[0] == 0x00 && addr[1] == 0x64 && addr[2] == 0xFF && addr[3] == 0x9B {
            if addr[4..<12].allSatisfy({ $0 == 0 }) || (addr[4] == 0x00 && addr[5] == 0x01) {
                return .nat64Prefix
            }
        }
        // fe80::/10 (Link-local)
        if addr[0] == 0xFE && (addr[1] & 0xC0) == 0x80 {
            return .linkLocalOrMetadata
        }
        // fc00::/7 (Unique Local Address / ULA)
        if (addr[0] & 0xFE) == 0xFC {
            return .ula
        }
        // ff02::fb (IPv6 mDNS)
        if addr[0] == 0xFF && addr[1] == 0x02 && addr[2..<15].allSatisfy({ $0 == 0 }) && addr[15] == 0xFB {
            return .mdns
        }
        // ff00::/8 (Multicast)
        if addr[0] == 0xFF {
            return .multicast
        }
        return nil
    }

    private func consumeICMPEchoQuota(now: TimeInterval) -> Bool {
        rateLock.lock()
        defer { rateLock.unlock() }
        if now - icmpWindowStart >= 1.0 || icmpWindowStart == 0 {
            icmpWindowStart = now
            icmpWindowCount = 1
            return true
        }
        if icmpWindowCount < config.maxICMPEchoPerSecond {
            icmpWindowCount += 1
            return true
        }
        return false
    }

    // MARK: - Byte & Address Helpers

    private static func isBroadcastMAC(_ mac: [UInt8]) -> Bool {
        mac.count == 6 && mac.allSatisfy { $0 == 0xFF }
    }

    private static func isMulticastMAC(_ mac: [UInt8]) -> Bool {
        // Ethernet multicast bit (LSB of first octet == 1) excluding broadcast
        mac.count == 6 && (mac[0] & 0x01) == 0x01 && !isBroadcastMAC(mac)
    }

    private static func readUInt16BE(_ bytes: [UInt8], at index: Int) -> UInt16 {
        (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
    }

    private static func readUInt32BE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24) |
            (UInt32(bytes[index + 1]) << 16) |
            (UInt32(bytes[index + 2]) << 8) |
            UInt32(bytes[index + 3])
    }

    static func parseIPv4(_ address: String) -> UInt32? {
        var addr = in_addr()
        guard address.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    static func parseIPv6(_ address: String) -> Data? {
        var addr = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Data($0) }
    }

    private static func formatIPv4(_ ip: UInt32) -> String {
        "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    private static func formatIPv6(_ addr: [UInt8]) -> String {
        var raw = in6_addr()
        withUnsafeMutableBytes(of: &raw) { dst in
            for i in 0..<min(16, addr.count) {
                dst[i] = addr[i]
            }
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &raw, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return "invalid-ipv6"
        }
        let utf8 = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: utf8, as: UTF8.self)
    }
}

// MARK: - Mandatory Ditto Egress Relay Transport (Fail-Closed)

enum EgressRelayError: LocalizedError, Equatable {
    case relayUnconfigured
    case relayDisconnected(String)
    case relayUnreachable(endpoint: String, reason: String)
    case authenticationFailed(String)
    case protocolError(String)
    case socketPairCreationFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .relayUnconfigured:
            return "Ditto Egress Relay is not configured (fail-closed; refusing fallback to host NAT)"
        case .relayDisconnected(let endpoint):
            return "Ditto Egress Relay '\(endpoint)' is disconnected (fail-closed)"
        case .relayUnreachable(let endpoint, let reason):
            return "Ditto Egress Relay '\(endpoint)' unreachable: \(reason)"
        case .authenticationFailed(let reason):
            return "Ditto Egress Relay authentication failed (fail-closed): \(reason)"
        case .protocolError(let reason):
            return "Ditto Egress Relay protocol error: \(reason)"
        case .socketPairCreationFailed(let code):
            return "Failed to create AF_UNIX SOCK_DGRAM socketpair (errno \(code))"
        }
    }
}

/// Result returned by `DittoEgressRelayClient.connectAndAuthenticate` on a valid `auth_ok` handshake.
struct EgressRelayAuthResult: Codable, Sendable, Equatable {
    var nodeId: String
    var expiresAt: Int64
    var egressIp: String?

    init(nodeId: String, expiresAt: Int64, egressIp: String? = nil) {
        self.nodeId = nodeId
        self.expiresAt = expiresAt
        self.egressIp = egressIp
    }
}

/// Health and counter telemetry returned by `DittoEgressRelayClient.ping()` on a `pong` frame.
struct EgressRelayPong: Codable, Sendable, Equatable {
    var nodeId: String
    var forwardedFrames: UInt64
    var droppedFrames: UInt64
    var egressIp: String?

    init(
        nodeId: String,
        forwardedFrames: UInt64,
        droppedFrames: UInt64,
        egressIp: String? = nil
    ) {
        self.nodeId = nodeId
        self.forwardedFrames = forwardedFrames
        self.droppedFrames = droppedFrames
        self.egressIp = egressIp
    }
}

/// Abstract transport to the mandatory Ditto Egress Relay.
/// Permitted outbound guest frames are sent exclusively through this transport;
/// if `isConnected` is false or `sendFrame` throws, the bridge drops traffic fail-closed.
protocol EgressRelayTransport: Sendable {
    var endpoint: String { get }
    var isConnected: Bool { get }
    func sendFrame(_ frame: Data) throws
    func receiveFrame() -> Data?
    func disconnect()
}

/// Transport scheme parsed from a Ditto Egress Relay endpoint string.
enum RelayEndpointScheme: String, Sendable, Equatable {
    case tls
    case tcp
    case implicit
}

/// Validated Ditto Egress Relay endpoint preserving its declared transport scheme.
struct ParsedRelayEndpoint: Sendable, Equatable {
    let scheme: RelayEndpointScheme
    let host: String
    let port: UInt16

    var hostPort: String {
        if host.contains(":") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }
}

/// Length-prefixed framed client for connecting to a Ditto Egress Relay endpoint.
/// Authenticated sessions (`connectAndAuthenticate`) strictly require TLS 1.2+ with X.509
/// certificate verification and fail closed rather than transmitting session tokens over plaintext TCP.
final class DittoEgressRelayClient: EgressRelayTransport, @unchecked Sendable {
    static let maxFrameLength = 65_536

    /// Thread-safe TLS 1.2+ stream backed by `Network.framework` (`NWConnection`) with strict
    /// X.509 certificate + hostname evaluation and bounded backpressure.
    private final class TLSRelayStream: @unchecked Sendable {
        private static let maxBufferedBytes = 1_048_576
        private static let resumePumpThresholdBytes = 524_288

        private let nwConnection: NWConnection
        private let ioQueue: DispatchQueue
        private let condition = NSCondition()
        private var buffer = Data()
        private var readOffset = 0
        private var closed = false
        private var eof = false
        private var pumpPaused = false
        private var connectFinished = false
        private var connectErrorMessage: String?

        private init(connection: NWConnection, ioQueue: DispatchQueue) {
            self.nwConnection = connection
            self.ioQueue = ioQueue
        }

        static func connect(
            endpointLabel: String,
            host: String,
            port: UInt16,
            timeoutSeconds: Int,
            trustAnchors: [SecCertificate]?
        ) throws -> TLSRelayStream {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw EgressRelayError.relayUnreachable(endpoint: endpointLabel, reason: "Invalid port \(port)")
            }

            let ioQueue = DispatchQueue(label: "ditto.egress-relay.tls.\(UUID().uuidString)")
            let tlsOptions = NWProtocolTLS.Options()
            let secOpts = tlsOptions.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
            sec_protocol_options_set_tls_server_name(secOpts, host)

            let pinnedAnchors = trustAnchors
            sec_protocol_options_set_verify_block(secOpts, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                let sslPolicy = SecPolicyCreateSSL(true, host as CFString)
                SecTrustSetPolicies(secTrust, sslPolicy)
                if let pinnedAnchors, !pinnedAnchors.isEmpty {
                    SecTrustSetAnchorCertificates(secTrust, pinnedAnchors as CFArray)
                    SecTrustSetAnchorCertificatesOnly(secTrust, true)
                }
                var cfError: CFError?
                let valid = SecTrustEvaluateWithError(secTrust, &cfError)
                complete(valid)
            }, ioQueue)

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = max(1, timeoutSeconds)
            let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)

            let nwConn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
            let stream = TLSRelayStream(connection: nwConn, ioQueue: ioQueue)

            nwConn.stateUpdateHandler = { [weak stream] state in
                guard let stream else { return }
                stream.handleStateUpdate(state)
            }
            nwConn.start(queue: ioQueue)

            let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(max(1, timeoutSeconds))
            stream.condition.lock()
            while !stream.connectFinished {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 {
                    break
                }
                stream.condition.wait(until: Date().addingTimeInterval(remaining))
            }
            let succeeded = stream.connectFinished && !stream.closed && stream.connectErrorMessage == nil
            let errMsg = stream.connectErrorMessage ?? "TLS handshake timed out"
            stream.condition.unlock()

            guard succeeded else {
                stream.close()
                throw EgressRelayError.relayUnreachable(endpoint: endpointLabel, reason: errMsg)
            }
            return stream
        }

        private func handleStateUpdate(_ state: NWConnection.State) {
            var shouldStartPump = false
            condition.lock()
            switch state {
            case .ready:
                if !closed && !connectFinished {
                    connectErrorMessage = nil
                    connectFinished = true
                    shouldStartPump = true
                }
                condition.broadcast()
            case .waiting(let err):
                // Waiting is transient (e.g. brief path/DNS wait) and can recover to .ready;
                // retain the latest error for diagnostics if the connect timeout expires,
                // without marking the connection closed or terminally failed.
                if !connectFinished {
                    connectErrorMessage = "TLS connection waiting: \(err.localizedDescription)"
                }
            case .failed(let err):
                if !connectFinished {
                    connectErrorMessage = "TLS handshake failed: \(err.localizedDescription)"
                    connectFinished = true
                }
                closed = true
                eof = true
                condition.broadcast()
            case .cancelled:
                if !connectFinished {
                    connectErrorMessage = "TLS connection cancelled"
                    connectFinished = true
                }
                closed = true
                eof = true
                condition.broadcast()
            default:
                break
            }
            condition.unlock()

            if shouldStartPump {
                scheduleReceive()
            }
        }

        private func scheduleReceive() {
            nwConnection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                var continuePumping = false
                self.condition.lock()
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                }
                if isComplete || error != nil {
                    self.eof = true
                    self.closed = true
                } else if !self.closed {
                    let unread = self.buffer.count - self.readOffset
                    if unread >= Self.maxBufferedBytes {
                        self.pumpPaused = true
                    } else {
                        continuePumping = true
                    }
                }
                self.condition.broadcast()
                self.condition.unlock()

                if continuePumping {
                    self.scheduleReceive()
                }
            }
        }

        var isOpen: Bool {
            condition.lock()
            defer { condition.unlock() }
            return !closed && !eof
        }

        func sendAll(_ data: Data, timeoutSeconds: Int) -> Bool {
            guard isOpen else { return false }
            let sendCondition = NSCondition()
            final class SendState: @unchecked Sendable {
                var done = false
                var ok = false
            }
            let state = SendState()

            nwConnection.send(content: data, completion: .contentProcessed { error in
                sendCondition.lock()
                state.ok = (error == nil)
                state.done = true
                sendCondition.broadcast()
                sendCondition.unlock()
            })

            let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(max(1, timeoutSeconds))
            sendCondition.lock()
            while !state.done {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                sendCondition.wait(until: Date().addingTimeInterval(remaining))
            }
            let result = state.done && state.ok
            sendCondition.unlock()
            return result
        }

        func readExactUntilDeadline(count: Int, deadline: TimeInterval) -> Data? {
            var shouldResumePump = false
            condition.lock()
            while (buffer.count - readOffset) < count {
                if closed || eof {
                    condition.unlock()
                    return nil
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 {
                    condition.unlock()
                    return nil
                }
                condition.wait(until: Date().addingTimeInterval(remaining))
            }
            let chunk = consumeLocked(count: count, shouldResumePump: &shouldResumePump)
            condition.unlock()
            if shouldResumePump {
                scheduleReceive()
            }
            return chunk
        }

        func readExact(
            count: Int,
            allowIdleTimeout: Bool,
            frameAssemblyTimeoutSeconds: TimeInterval,
            deadline: inout TimeInterval?
        ) -> (ReadOutcome, Data?) {
            if !allowIdleTimeout && deadline == nil {
                deadline = ProcessInfo.processInfo.systemUptime + frameAssemblyTimeoutSeconds
            }
            var shouldResumePump = false
            condition.lock()
            while (buffer.count - readOffset) < count {
                let unread = buffer.count - readOffset
                if closed || eof {
                    condition.unlock()
                    return (.failed, nil)
                }
                if unread > 0 && deadline == nil {
                    deadline = ProcessInfo.processInfo.systemUptime + frameAssemblyTimeoutSeconds
                }
                let waitSeconds: TimeInterval
                if let dl = deadline {
                    let remaining = dl - ProcessInfo.processInfo.systemUptime
                    if remaining <= 0 {
                        condition.unlock()
                        return (.failed, nil)
                    }
                    waitSeconds = remaining
                } else if allowIdleTimeout {
                    waitSeconds = 0.25
                } else {
                    waitSeconds = frameAssemblyTimeoutSeconds
                }

                let signaled = condition.wait(until: Date().addingTimeInterval(waitSeconds))
                if !signaled && allowIdleTimeout && (buffer.count - readOffset) == 0 && !closed && !eof {
                    condition.unlock()
                    return (.idleTimeout, nil)
                }
            }
            let chunk = consumeLocked(count: count, shouldResumePump: &shouldResumePump)
            if deadline == nil {
                deadline = ProcessInfo.processInfo.systemUptime + frameAssemblyTimeoutSeconds
            }
            condition.unlock()
            if shouldResumePump {
                scheduleReceive()
            }
            return (.success, chunk)
        }

        private func consumeLocked(count: Int, shouldResumePump: inout Bool) -> Data {
            let start = buffer.startIndex + readOffset
            let end = start + count
            let out = Data(buffer[start..<end])
            readOffset += count
            if readOffset == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.count <= 65_536)
                readOffset = 0
            } else if readOffset >= 16_384 {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + readOffset))
                readOffset = 0
            }
            if pumpPaused && !closed && !eof && (buffer.count - readOffset) < Self.resumePumpThresholdBytes {
                pumpPaused = false
                shouldResumePump = true
            }
            return out
        }

        func close() {
            condition.lock()
            let wasClosed = closed
            closed = true
            eof = true
            condition.broadcast()
            condition.unlock()
            if !wasClosed {
                nwConnection.cancel()
            }
        }

        deinit {
            close()
        }
    }

    /// Reference-counted transport wrapper (either a TLS `TLSRelayStream` for authenticated sessions
    /// or a legacy POSIX socket FD for unauthenticated local framing tests) ensuring `close()` never
    /// races with in-flight I/O and stale failures can never tear down a replacement connection.
    private final class RelayConnection {
        private let lock = NSLock()
        private var fd: Int32
        let tlsStream: TLSRelayStream?
        private var closing = false
        private var inFlightOps = 0
        private var storedAuthResult: EgressRelayAuthResult?

        init(fd: Int32) {
            self.fd = fd
            self.tlsStream = nil
        }

        init(tlsStream: TLSRelayStream) {
            self.fd = -1
            self.tlsStream = tlsStream
        }

        var isTLS: Bool { tlsStream != nil }

        var isOpen: Bool {
            if let tlsStream {
                lock.lock()
                let closedFlag = closing
                lock.unlock()
                return !closedFlag && tlsStream.isOpen
            }
            lock.lock()
            defer { lock.unlock() }
            return !closing && fd >= 0
        }

        var authResult: EgressRelayAuthResult? {
            get {
                guard isOpen else { return nil }
                lock.lock()
                defer { lock.unlock() }
                return storedAuthResult
            }
            set {
                guard isOpen else { return }
                lock.lock()
                if !closing {
                    storedAuthResult = newValue
                }
                lock.unlock()
            }
        }

        func acquireFD() -> Int32? {
            lock.lock()
            defer { lock.unlock() }
            guard !closing, fd >= 0 else { return nil }
            inFlightOps += 1
            return fd
        }

        func releaseFD() {
            lock.lock()
            inFlightOps = max(0, inFlightOps - 1)
            let fdToClose: Int32
            if closing && inFlightOps == 0 && fd >= 0 {
                fdToClose = fd
                fd = -1
            } else {
                fdToClose = -1
            }
            lock.unlock()
            if fdToClose >= 0 {
                Darwin.close(fdToClose)
            }
        }

        func close() {
            if let tlsStream {
                lock.lock()
                closing = true
                lock.unlock()
                tlsStream.close()
                return
            }

            lock.lock()
            guard !closing, fd >= 0 else {
                lock.unlock()
                return
            }
            closing = true
            let fdToShutdown = fd
            let fdToClose: Int32
            if inFlightOps == 0 {
                fdToClose = fd
                fd = -1
            } else {
                fdToClose = -1
            }
            lock.unlock()

            _ = Darwin.shutdown(fdToShutdown, SHUT_RDWR)
            if fdToClose >= 0 {
                Darwin.close(fdToClose)
            }
        }

        deinit {
            close()
        }
    }

    private enum ReadOutcome {
        case success
        case idleTimeout
        case failed
    }

    let endpoint: String
    private let lock = NSLock()
    private let writeLock = NSLock()
    private let readLock = NSLock()
    private var connection: RelayConnection?
    private let frameAssemblyTimeoutSeconds: TimeInterval
    private let tlsTrustAnchors: [SecCertificate]?
    private var storedSessionToken: String?

    init(
        endpoint: String,
        frameAssemblyTimeoutSeconds: TimeInterval = 10.0,
        sessionToken: String? = nil,
        tlsTrustAnchors: [SecCertificate]? = nil
    ) {
        self.endpoint = endpoint
        self.frameAssemblyTimeoutSeconds = max(0.25, frameAssemblyTimeoutSeconds)
        self.storedSessionToken = sessionToken
        self.tlsTrustAnchors = tlsTrustAnchors
    }

    /// Loads one or more X.509 certificates from a PEM or DER file for custom CA trust anchoring.
    static func loadCertificates(fromPEMOrDERFileAt path: String) throws -> [SecCertificate] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var certs: [SecCertificate] = []

        if let text = String(data: data, encoding: .utf8),
           text.contains("-----BEGIN CERTIFICATE-----") {
            let beginMarker = "-----BEGIN CERTIFICATE-----"
            let endMarker = "-----END CERTIFICATE-----"
            var searchStart = text.startIndex
            while let beginRange = text.range(of: beginMarker, range: searchStart..<text.endIndex),
                  let endRange = text.range(of: endMarker, range: beginRange.upperBound..<text.endIndex) {
                let body = text[beginRange.upperBound..<endRange.lowerBound]
                    .components(separatedBy: .whitespacesAndNewlines)
                    .joined()
                if let der = Data(base64Encoded: body),
                   let cert = SecCertificateCreateWithData(nil, der as CFData) {
                    certs.append(cert)
                }
                searchStart = endRange.upperBound
            }
        } else if let cert = SecCertificateCreateWithData(nil, data as CFData) {
            certs.append(cert)
        }

        guard !certs.isEmpty else {
            throw EgressRelayError.protocolError("No valid X.509 certificates found at '\(path)'")
        }
        return certs
    }

    /// Optional HS256 session JWT used for authenticated relay sessions.
    /// Never logged or included in error descriptions.
    var sessionToken: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedSessionToken
        }
        set {
            lock.lock()
            storedSessionToken = newValue
            lock.unlock()
        }
    }

    var isConnected: Bool {
        lock.lock()
        let current = connection
        lock.unlock()
        return current?.isOpen == true
    }

    var isAuthenticated: Bool {
        lock.lock()
        let current = connection
        lock.unlock()
        return current?.authResult != nil
    }

    var authResult: EgressRelayAuthResult? {
        lock.lock()
        let current = connection
        lock.unlock()
        return current?.authResult
    }

    /// Parses a relay endpoint string (`tls://host:port`, `tcp://host:port`, or bare
    /// `host:port` / `[ipv6]:port`) preserving its declared transport scheme.
    static func parseEndpoint(_ raw: String) throws -> ParsedRelayEndpoint {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let scheme: RelayEndpointScheme
        if lower.hasPrefix("tls://") {
            scheme = .tls
            trimmed = String(trimmed.dropFirst("tls://".count))
        } else if lower.hasPrefix("tcp://") {
            scheme = .tcp
            trimmed = String(trimmed.dropFirst("tcp://".count))
        } else if trimmed.contains("://") {
            throw EgressRelayError.relayUnreachable(endpoint: raw, reason: "Unsupported relay scheme (use tls://)")
        } else {
            scheme = .implicit
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard EgressTunnelConfig.isValidEndpoint(trimmed),
              let lastColon = trimmed.lastIndex(of: ":") else {
            throw EgressRelayError.relayUnreachable(endpoint: raw, reason: "Invalid endpoint syntax")
        }
        var host = String(trimmed[..<lastColon])
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard let port = UInt16(trimmed[trimmed.index(after: lastColon)...]), port > 0 else {
            throw EgressRelayError.relayUnreachable(endpoint: raw, reason: "Invalid endpoint port")
        }
        return ParsedRelayEndpoint(scheme: scheme, host: host, port: port)
    }

    /// Normalizes a relay endpoint string into a validated `host:port` address.
    static func normalizeEndpoint(_ raw: String) throws -> String {
        try parseEndpoint(raw).hostPort
    }

    /// Establishes a non-blocking, strictly timeout-bounded connection to the configured
    /// `host:port` Ditto Egress Relay so black-holed endpoints never stall the VM driver actor.
    /// Uses TLS for `tls://` endpoints and plain TCP for unauthenticated local/legacy connections.
    func connect(timeoutSeconds: Int = 5) throws {
        let parsed = try Self.parseEndpoint(endpoint)
        if parsed.scheme == .tls {
            _ = try connectTLSReturningConnection(parsed: parsed, timeoutSeconds: timeoutSeconds)
        } else {
            _ = try connectReturningConnection(timeoutSeconds: timeoutSeconds)
        }
    }

    private func connectTLSReturningConnection(
        parsed: ParsedRelayEndpoint,
        timeoutSeconds: Int
    ) throws -> RelayConnection {
        let stream = try TLSRelayStream.connect(
            endpointLabel: endpoint,
            host: parsed.host,
            port: parsed.port,
            timeoutSeconds: max(1, timeoutSeconds),
            trustAnchors: tlsTrustAnchors
        )
        let newConnection = RelayConnection(tlsStream: stream)
        lock.lock()
        let previous = connection
        connection = newConnection
        lock.unlock()
        previous?.close()
        return newConnection
    }

    private func connectReturningConnection(timeoutSeconds: Int) throws -> RelayConnection {
        let normalized = try Self.normalizeEndpoint(endpoint)
        guard let lastColon = normalized.lastIndex(of: ":") else {
            throw EgressRelayError.relayUnreachable(endpoint: endpoint, reason: "Invalid endpoint syntax")
        }
        var host = String(normalized[..<lastColon])
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        let port = String(normalized[normalized.index(after: lastColon)...])

        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC

        var res: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(host, port, &hints, &res)
        guard gai == 0, let firstAddr = res else {
            throw EgressRelayError.relayUnreachable(
                endpoint: endpoint,
                reason: String(cString: gai_strerror(gai))
            )
        }
        defer { freeaddrinfo(firstAddr) }

        let clampedTimeout = max(1, timeoutSeconds)
        let overallDeadline = ProcessInfo.processInfo.systemUptime + TimeInterval(clampedTimeout)
        var sockFD: Int32 = -1
        var lastErrno: Int32 = ECONNREFUSED
        var ptr: UnsafeMutablePointer<addrinfo>? = firstAddr

        while let current = ptr {
            let remaining = overallDeadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                lastErrno = ETIMEDOUT
                break
            }
            let candidate = Darwin.socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            if candidate >= 0 {
                _ = Darwin.fcntl(candidate, F_SETFD, FD_CLOEXEC)
                var noSigPipe: Int32 = 1
                _ = Darwin.setsockopt(candidate, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                let connectErr = Self.connectNonBlocking(
                    fd: candidate,
                    addr: current.pointee.ai_addr,
                    addrLen: current.pointee.ai_addrlen,
                    deadline: overallDeadline
                )
                if connectErr == 0 {
                    var rcvTV = timeval(tv_sec: 0, tv_usec: 250_000)
                    var sndTV = timeval(tv_sec: clampedTimeout, tv_usec: 0)
                    _ = Darwin.setsockopt(candidate, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
                    _ = Darwin.setsockopt(candidate, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))
                    sockFD = candidate
                    break
                }
                lastErrno = connectErr
                Darwin.close(candidate)
            }
            ptr = current.pointee.ai_next
        }

        guard sockFD >= 0 else {
            throw EgressRelayError.relayUnreachable(
                endpoint: endpoint,
                reason: String(cString: strerror(lastErrno))
            )
        }

        let newConnection = RelayConnection(fd: sockFD)
        lock.lock()
        let previous = connection
        connection = newConnection
        lock.unlock()
        previous?.close()
        return newConnection
    }

    private static func connectNonBlocking(
        fd: Int32,
        addr: UnsafePointer<sockaddr>,
        addrLen: socklen_t,
        deadline: TimeInterval
    ) -> Int32 {
        let origFlags = Darwin.fcntl(fd, F_GETFL, 0)
        guard origFlags >= 0, Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) == 0 else {
            return errno
        }
        defer {
            _ = Darwin.fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
        }

        if Darwin.connect(fd, addr, addrLen) == 0 {
            return 0
        }
        if errno != EINPROGRESS {
            return errno
        }

        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                return ETIMEDOUT
            }
            let waitMs = max(1, Int32(min(remaining * 1000.0, Double(Int32.max))))
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = Darwin.poll(&pfd, 1, waitMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if ready == 0 {
                return ETIMEDOUT
            }
            var soError: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) != 0 {
                return errno
            }
            return soError
        }
    }

    /// Connects over TLS 1.2+ with X.509 certificate verification and performs the length-prefixed
    /// JSON HS256 JWT authentication handshake matching `cmd/mac-egress-relay` byte-for-byte.
    /// Fails closed on plaintext `tcp://` endpoints, untrusted certificates, or handshake errors so
    /// the bearer session token is never transmitted over an unencrypted connection.
    @discardableResult
    func connectAndAuthenticate(sessionToken: String, timeoutSeconds: Int = 5) throws -> EgressRelayAuthResult {
        let trimmedToken = sessionToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            disconnect()
            throw EgressRelayError.authenticationFailed("Session token must be non-empty")
        }

        let parsed = try Self.parseEndpoint(endpoint)
        guard parsed.scheme != .tcp else {
            disconnect()
            throw EgressRelayError.authenticationFailed(
                "Refusing to transmit session token over plaintext tcp:// endpoint; TLS is required"
            )
        }

        let clampedTimeout = max(1, timeoutSeconds)

        lock.lock()
        storedSessionToken = trimmedToken
        lock.unlock()

        writeLock.lock()
        defer { writeLock.unlock() }
        readLock.lock()
        defer { readLock.unlock() }

        let current = try connectTLSReturningConnection(parsed: parsed, timeoutSeconds: clampedTimeout)
        let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(clampedTimeout)

        struct AuthRequest: Encodable {
            let type: String
            let sessionToken: String
        }
        struct AuthResponse: Decodable {
            let type: String
            let nodeId: String?
            let expiresAt: Int64?
            let egressIp: String?
            let error: String?
            let message: String?
            let reason: String?
        }

        let reqData: Data
        do {
            reqData = try JSONEncoder().encode(AuthRequest(type: "auth", sessionToken: trimmedToken))
        } catch {
            disconnect(ifMatching: current)
            throw EgressRelayError.authenticationFailed("Failed to encode auth handshake payload")
        }

        do {
            try sendFrameUnlocked(reqData, on: current)
        } catch {
            disconnect(ifMatching: current)
            throw EgressRelayError.authenticationFailed("Failed to transmit auth handshake frame")
        }

        guard let responseData = receiveFrameStrictUnlocked(on: current, deadline: deadline) else {
            disconnect(ifMatching: current)
            throw EgressRelayError.authenticationFailed("Relay closed connection or timed out awaiting auth response")
        }

        let response: AuthResponse
        do {
            response = try JSONDecoder().decode(AuthResponse.self, from: responseData)
        } catch {
            disconnect(ifMatching: current)
            throw EgressRelayError.authenticationFailed("Malformed JSON response from relay during auth handshake")
        }

        guard response.type == "auth_ok" else {
            let detail = response.error ?? response.message ?? response.reason ?? "unexpected response type '\(response.type)'"
            disconnect(ifMatching: current)
            throw EgressRelayError.authenticationFailed(detail)
        }

        guard let nodeId = response.nodeId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !nodeId.isEmpty,
              let expiresAt = response.expiresAt else {
            disconnect(ifMatching: current)
            throw EgressRelayError.authenticationFailed("Relay auth_ok response missing required nodeId or expiresAt")
        }

        let result = EgressRelayAuthResult(
            nodeId: nodeId,
            expiresAt: expiresAt,
            egressIp: response.egressIp
        )

        current.authResult = result
        return result
    }

    /// Sends a length-prefixed JSON `{"type":"ping"}` frame over the authenticated relay socket
    /// and decodes the `{"type":"pong",...}` response. Pins the authenticated connection for the
    /// full exchange so concurrent reconnections can never be raced or torn down.
    func ping(timeoutSeconds: Int = 5) throws -> EgressRelayPong {
        struct PingRequest: Encodable {
            let type: String
        }
        struct PongResponse: Decodable {
            let type: String
            let nodeId: String?
            let forwardedFrames: UInt64?
            let droppedFrames: UInt64?
            let egressIp: String?
            let error: String?
            let message: String?
        }

        writeLock.lock()
        defer { writeLock.unlock() }
        readLock.lock()
        defer { readLock.unlock() }

        lock.lock()
        let current = connection
        lock.unlock()

        guard let current, current.isOpen, let pinnedAuth = current.authResult else {
            throw EgressRelayError.relayDisconnected(endpoint)
        }

        let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(max(1, timeoutSeconds))

        let reqData = try JSONEncoder().encode(PingRequest(type: "ping"))
        try sendFrameUnlocked(reqData, on: current)

        guard let responseData = receiveFrameStrictUnlocked(on: current, deadline: deadline) else {
            disconnect(ifMatching: current)
            throw EgressRelayError.relayDisconnected(endpoint)
        }

        let response: PongResponse
        do {
            response = try JSONDecoder().decode(PongResponse.self, from: responseData)
        } catch {
            disconnect(ifMatching: current)
            throw EgressRelayError.protocolError("Malformed JSON response to ping")
        }

        guard response.type == "pong" else {
            let detail = response.error ?? response.message ?? "unexpected response type '\(response.type)'"
            disconnect(ifMatching: current)
            throw EgressRelayError.protocolError("Expected pong response from relay: \(detail)")
        }

        return EgressRelayPong(
            nodeId: response.nodeId ?? pinnedAuth.nodeId,
            forwardedFrames: response.forwardedFrames ?? 0,
            droppedFrames: response.droppedFrames ?? 0,
            egressIp: response.egressIp
        )
    }

    func sendFrame(_ frame: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }

        lock.lock()
        let current = connection
        lock.unlock()

        guard let current else {
            throw EgressRelayError.relayDisconnected(endpoint)
        }
        try sendFrameUnlocked(frame, on: current)
    }

    private func sendFrameUnlocked(_ frame: Data, on current: RelayConnection) throws {
        guard frame.count >= 1, frame.count <= Self.maxFrameLength else {
            throw EgressRelayError.protocolError(
                "Frame length \(frame.count) out of bounds (1...\(Self.maxFrameLength))"
            )
        }

        // 4-byte big-endian frame length prefix + payload bytes
        var header = UInt32(frame.count).bigEndian
        var payload = Data(bytes: &header, count: 4)
        payload.append(frame)

        if let tlsStream = current.tlsStream {
            guard tlsStream.sendAll(payload, timeoutSeconds: 5) else {
                disconnect(ifMatching: current)
                throw EgressRelayError.relayDisconnected(endpoint)
            }
            return
        }

        guard let activeFD = current.acquireFD() else {
            throw EgressRelayError.relayDisconnected(endpoint)
        }
        defer { current.releaseFD() }

        let writeOK: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(activeFD, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
        if !writeOK {
            disconnect(ifMatching: current)
            throw EgressRelayError.relayDisconnected(endpoint)
        }
    }

    func receiveFrame() -> Data? {
        readLock.lock()
        defer { readLock.unlock() }

        lock.lock()
        let current = connection
        lock.unlock()

        guard let current else { return nil }

        if let tlsStream = current.tlsStream {
            var frameDeadline: TimeInterval?
            let (hdrOutcome, hdrData) = tlsStream.readExact(
                count: 4,
                allowIdleTimeout: true,
                frameAssemblyTimeoutSeconds: frameAssemblyTimeoutSeconds,
                deadline: &frameDeadline
            )
            switch hdrOutcome {
            case .success:
                break
            case .idleTimeout:
                return nil
            case .failed:
                disconnect(ifMatching: current)
                return nil
            }
            guard let hdrData, hdrData.count == 4 else {
                disconnect(ifMatching: current)
                return nil
            }
            let frameLen = (Int(hdrData[0]) << 24) | (Int(hdrData[1]) << 16) | (Int(hdrData[2]) << 8) | Int(hdrData[3])
            guard frameLen >= 1, frameLen <= Self.maxFrameLength else {
                disconnect(ifMatching: current)
                return nil
            }
            let (bodyOutcome, bodyData) = tlsStream.readExact(
                count: frameLen,
                allowIdleTimeout: false,
                frameAssemblyTimeoutSeconds: frameAssemblyTimeoutSeconds,
                deadline: &frameDeadline
            )
            guard bodyOutcome == .success, let bodyData else {
                disconnect(ifMatching: current)
                return nil
            }
            return bodyData
        }

        guard let activeFD = current.acquireFD() else {
            return nil
        }
        defer { current.releaseFD() }

        var lenBuf = [UInt8](repeating: 0, count: 4)
        var frameDeadline: TimeInterval?
        switch readExact(
            fd: activeFD,
            connection: current,
            into: &lenBuf,
            count: 4,
            allowIdleTimeout: true,
            deadline: &frameDeadline
        ) {
        case .success:
            break
        case .idleTimeout:
            return nil
        case .failed:
            disconnect(ifMatching: current)
            return nil
        }

        let frameLen = (Int(lenBuf[0]) << 24) | (Int(lenBuf[1]) << 16) | (Int(lenBuf[2]) << 8) | Int(lenBuf[3])
        guard frameLen >= 1, frameLen <= Self.maxFrameLength else {
            disconnect(ifMatching: current)
            return nil
        }
        var frameBuf = [UInt8](repeating: 0, count: frameLen)
        switch readExact(
            fd: activeFD,
            connection: current,
            into: &frameBuf,
            count: frameLen,
            allowIdleTimeout: false,
            deadline: &frameDeadline
        ) {
        case .success:
            return Data(frameBuf)
        case .idleTimeout, .failed:
            disconnect(ifMatching: current)
            return nil
        }
    }

    /// Reads one complete length-prefixed frame from `current` before `deadline`, failing
    /// closed on timeout, EOF, or invalid length. Requires `readLock` to be held by caller.
    private func receiveFrameStrictUnlocked(on current: RelayConnection, deadline: TimeInterval) -> Data? {
        if let tlsStream = current.tlsStream {
            guard let hdrData = tlsStream.readExactUntilDeadline(count: 4, deadline: deadline),
                  hdrData.count == 4 else {
                disconnect(ifMatching: current)
                return nil
            }
            let frameLen = (Int(hdrData[0]) << 24) | (Int(hdrData[1]) << 16) | (Int(hdrData[2]) << 8) | Int(hdrData[3])
            guard frameLen >= 1, frameLen <= Self.maxFrameLength else {
                disconnect(ifMatching: current)
                return nil
            }
            guard let bodyData = tlsStream.readExactUntilDeadline(count: frameLen, deadline: deadline) else {
                disconnect(ifMatching: current)
                return nil
            }
            return bodyData
        }

        guard let activeFD = current.acquireFD() else {
            return nil
        }
        defer { current.releaseFD() }

        var lenBuf = [UInt8](repeating: 0, count: 4)
        guard readExactUntilDeadline(fd: activeFD, into: &lenBuf, count: 4, deadline: deadline) else {
            disconnect(ifMatching: current)
            return nil
        }

        let frameLen = (Int(lenBuf[0]) << 24) | (Int(lenBuf[1]) << 16) | (Int(lenBuf[2]) << 8) | Int(lenBuf[3])
        guard frameLen >= 1, frameLen <= Self.maxFrameLength else {
            disconnect(ifMatching: current)
            return nil
        }

        var frameBuf = [UInt8](repeating: 0, count: frameLen)
        guard readExactUntilDeadline(fd: activeFD, into: &frameBuf, count: frameLen, deadline: deadline) else {
            disconnect(ifMatching: current)
            return nil
        }
        return Data(frameBuf)
    }

    func disconnect() {
        disconnect(ifMatching: nil)
    }

    private func disconnect(ifMatching expected: RelayConnection?) {
        lock.lock()
        if let expected, connection !== expected {
            lock.unlock()
            return
        }
        let old = connection
        connection = nil
        lock.unlock()
        old?.close()
    }

    deinit {
        disconnect()
    }

    private func readExactUntilDeadline(
        fd: Int32,
        into buffer: inout [UInt8],
        count: Int,
        deadline: TimeInterval
    ) -> Bool {
        var total = 0
        return buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while total < count {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 {
                    return false
                }
                let waitMs = max(1, Int32(min(remaining * 1000.0, Double(Int32.max))))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, waitMs)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if ready == 0 {
                    return false
                }
                if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                    return false
                }

                let n = Darwin.read(fd, base.advanced(by: total), count - total)
                if n < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                        continue
                    }
                    return false
                }
                if n == 0 {
                    return false
                }
                total += n
            }
            return true
        }
    }

    private func readExact(
        fd: Int32,
        connection: RelayConnection,
        into buffer: inout [UInt8],
        count: Int,
        allowIdleTimeout: Bool,
        deadline: inout TimeInterval?
    ) -> ReadOutcome {
        var total = 0
        if !allowIdleTimeout && deadline == nil {
            deadline = ProcessInfo.processInfo.systemUptime + frameAssemblyTimeoutSeconds
        }
        return buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return .failed }
            while total < count {
                if let dl = deadline, ProcessInfo.processInfo.systemUptime >= dl {
                    return .failed
                }
                let n = Darwin.read(fd, base.advanced(by: total), count - total)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        if allowIdleTimeout && total == 0 {
                            return .idleTimeout
                        }
                        if !connection.isOpen {
                            return .failed
                        }
                        if deadline == nil {
                            deadline = ProcessInfo.processInfo.systemUptime + frameAssemblyTimeoutSeconds
                        }
                        if let dl = deadline, ProcessInfo.processInfo.systemUptime >= dl {
                            return .failed
                        }
                        continue
                    }
                    return .failed
                }
                if n == 0 { return .failed }
                total += n
                if deadline == nil {
                    deadline = ProcessInfo.processInfo.systemUptime + frameAssemblyTimeoutSeconds
                }
                if total < count, let dl = deadline, ProcessInfo.processInfo.systemUptime >= dl {
                    return .failed
                }
            }
            return .success
        }
    }
}

/// In-memory mock relay transport for unit & adversarial red-team tests.
final class MockEgressRelayTransport: EgressRelayTransport, @unchecked Sendable {
    let endpoint: String
    private let lock = NSLock()
    private var connected: Bool
    private var sent: [Data] = []
    private var inboundQueue: [Data] = []

    init(endpoint: String = "egress.ditto.network:443", isConnected: Bool = true) {
        self.endpoint = endpoint
        self.connected = isConnected
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connected
    }

    var sentFrames: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    func setConnected(_ value: Bool) {
        lock.lock()
        connected = value
        lock.unlock()
    }

    func enqueueInboundFrame(_ frame: Data) {
        lock.lock()
        inboundQueue.append(frame)
        lock.unlock()
    }

    func sendFrame(_ frame: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard connected else {
            throw EgressRelayError.relayDisconnected(endpoint)
        }
        sent.append(frame)
    }

    func receiveFrame() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard connected, !inboundQueue.isEmpty else { return nil }
        return inboundQueue.removeFirst()
    }

    func disconnect() {
        lock.lock()
        connected = false
        lock.unlock()
    }
}

// MARK: - Userspace Network Bridge (`VZFileHandleNetworkDeviceAttachment` over `socketpair`)

/// Telemetry snapshot of frames processed by `UserspaceNetworkBridge`.
struct UserspaceBridgeStats: Codable, Sendable, Equatable {
    var forwardedFrames: Int
    var inboundFrames: Int = 0
    var droppedFrames: Int
    var localARPReplies: Int
    var dropCountsByReason: [String: Int]
}

/// Zero-LAN, zero-home-IP userspace network bridge for Apple Silicon macOS VMs.
///
/// Creates an `AF_UNIX / SOCK_DGRAM` `socketpair(2)`:
/// - `guestFileHandle` attaches directly to `VZFileHandleNetworkDeviceAttachment(fileHandle:)`.
/// - `hostFD` reads every raw Ethernet frame emitted by the guest VM, filters it through
///   `UserspacePacketFilter`, and forwards permitted traffic strictly to the configured
///   `EgressRelayTransport` (fail-closed if unconfigured or disconnected).
/// - A dedicated inbound receive loop delivers return frames from the relay back through
///   `hostFD` to the guest without blocking outbound guest frame processing.
/// - Requires ZERO root privileges and ZERO `pfctl` rules, and NEVER falls back to host `vmnet` NAT.
final class UserspaceNetworkBridge: @unchecked Sendable {
    let filter: UserspacePacketFilter
    let guestFileHandle: FileHandle

    private let lock = NSLock()
    private var hostFD: Int32
    private var wakeupReadFD: Int32 = -1
    private var wakeupWriteFD: Int32 = -1
    private var relay: (any EgressRelayTransport)?
    private var running = false
    private var forwardedCount = 0
    private var inboundCount = 0
    private var droppedCount = 0
    private var arpReplyCount = 0
    private var dropReasons: [UserspacePacketDropReason: Int] = [:]

    private let ioQueue = DispatchQueue(
        label: "com.ditto.mac-runner.userspace-net-bridge",
        qos: .userInitiated
    )
    private let relayReceiveQueue = DispatchQueue(
        label: "com.ditto.mac-runner.userspace-net-bridge.relay-rx",
        qos: .userInitiated
    )

    init(
        config: UserspaceNetworkBridgeConfig = UserspaceNetworkBridgeConfig(),
        relay: (any EgressRelayTransport)? = nil
    ) throws {
        var fds: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            throw EgressRelayError.socketPairCreationFailed(errno)
        }
        _ = Darwin.fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Increase datagram socket buffers for VM burst frames (up to 1 MiB, falling back cleanly).
        var bufSize: Int32 = 1_048_576
        _ = Darwin.setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fds[0], SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        self.filter = UserspacePacketFilter(config: config)
        self.hostFD = fds[0]
        self.guestFileHandle = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        self.relay = relay
    }

    var isRelayConfiguredAndConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return relay?.isConnected == true
    }

    /// Atomically attaches or swaps the active `EgressRelayTransport` (e.g. during
    /// short-lived HS256 egress session renewal), disconnecting the previous relay if replaced.
    func attachRelay(_ newRelay: (any EgressRelayTransport)?) {
        lock.lock()
        let previous = relay
        relay = newRelay
        lock.unlock()
        if let previous, (previous as AnyObject) !== (newRelay as AnyObject?) {
            previous.disconnect()
        }
    }

    var stats: UserspaceBridgeStats {
        lock.lock()
        defer { lock.unlock() }
        let mapped = Dictionary(uniqueKeysWithValues: dropReasons.map { ($0.key.rawValue, $0.value) })
        return UserspaceBridgeStats(
            forwardedFrames: forwardedCount,
            inboundFrames: inboundCount,
            droppedFrames: droppedCount,
            localARPReplies: arpReplyCount,
            dropCountsByReason: mapped
        )
    }

    private var isBridgeRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Delivers a valid Ethernet frame received from the Ditto Egress Relay back to the guest
    /// over the host end of the `socketpair(2)`. Only counts successful socket writes.
    @discardableResult
    func deliverInboundRelayFrame(_ frame: Data) -> Bool {
        guard frame.count >= 14, frame.count <= filter.config.maxFrameBytes else {
            return false
        }
        lock.lock()
        let activeHostFD = hostFD
        let isRunning = running
        lock.unlock()
        guard isRunning, activeHostFD >= 0 else {
            return false
        }
        guard Self.writeDatagram(frame, to: activeHostFD) else {
            return false
        }
        lock.lock()
        inboundCount += 1
        lock.unlock()
        return true
    }

    /// Evaluates and processes a single outbound guest Ethernet frame through the hard deny-list
    /// and mandatory fail-closed egress relay.
    @discardableResult
    func processGuestFrame(
        _ frame: Data,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> UserspacePacketDecision {
        let decision = filter.evaluate(frame: frame, now: now)
        switch decision {
        case .drop(let reason):
            recordDrop(reason)
            return .drop(reason)

        case .localARPReply(let replyFrame):
            lock.lock()
            let activeHostFD = hostFD
            lock.unlock()
            if activeHostFD >= 0, Self.writeDatagram(replyFrame, to: activeHostFD) {
                lock.lock()
                arpReplyCount += 1
                lock.unlock()
            }
            return .localARPReply(replyFrame)

        case .forwardToRelay:
            // Unconditional fail-closed enforcement: even after packet filtering passes,
            // reserved `direct_residential` egress is rejected today without future KYC authorization.
            guard filter.config.egressPolicy.isCurrentlyAuthorized else {
                recordDrop(.directResidentialNotAuthorized)
                return .drop(.directResidentialNotAuthorized)
            }

            lock.lock()
            let currentRelay = relay
            lock.unlock()

            guard let currentRelay else {
                recordDrop(.relayUnconfigured)
                return .drop(.relayUnconfigured)
            }
            guard currentRelay.isConnected else {
                recordDrop(.relayDisconnected)
                return .drop(.relayDisconnected)
            }

            do {
                try currentRelay.sendFrame(frame)
                lock.lock()
                forwardedCount += 1
                lock.unlock()
                return decision
            } catch {
                recordDrop(.relayDisconnected)
                return .drop(.relayDisconnected)
            }
        }
    }

    /// Starts the background userspace forwarding loop reading guest datagrams from `hostFD`.
    func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        guard hostFD >= 0 else {
            lock.unlock()
            throw EgressRelayError.socketPairCreationFailed(EBADF)
        }
        var wakePipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakePipe) == 0 else {
            let err = errno
            lock.unlock()
            throw EgressRelayError.socketPairCreationFailed(err)
        }
        _ = Darwin.fcntl(wakePipe[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(wakePipe[1], F_SETFD, FD_CLOEXEC)
        wakeupReadFD = wakePipe[0]
        wakeupWriteFD = wakePipe[1]
        running = true
        let activeHostFD = hostFD
        let activeWakeRead = wakePipe[0]
        let maxFrame = filter.config.maxFrameBytes
        lock.unlock()

        ioQueue.async { [weak self] in
            var buffer = [UInt8](repeating: 0, count: maxFrame)
            while true {
                var pfds: [pollfd] = [
                    pollfd(fd: activeHostFD, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: activeWakeRead, events: Int16(POLLIN), revents: 0)
                ]
                let ready = Darwin.poll(&pfds, nfds_t(pfds.count), 250)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    break
                }
                if (pfds[0].revents & Int16(POLLERR | POLLNVAL | POLLHUP)) != 0 {
                    break
                }
                if (pfds[0].revents & Int16(POLLIN)) != 0 {
                    let n = Darwin.read(activeHostFD, &buffer, buffer.count)
                    if n > 0 {
                        let frame = Data(buffer[0..<n])
                        _ = self?.processGuestFrame(frame)
                    } else if n == 0 {
                        break
                    }
                }
            }
        }

        // Dedicated relay-to-guest receive loop so inbound responses are delivered back over
        // `hostFD` without ever blocking guest-to-relay frame processing.
        relayReceiveQueue.async { [weak self] in
            while let self, self.isBridgeRunning {
                self.lock.lock()
                let currentRelay = self.relay
                self.lock.unlock()

                guard let currentRelay, currentRelay.isConnected else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                if let inboundFrame = currentRelay.receiveFrame() {
                    _ = self.deliverInboundRelayFrame(inboundFrame)
                } else if self.isBridgeRunning {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
    }

    /// Stops both userspace forwarding loops, disconnects the relay, and closes host-side descriptors.
    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let wWrite = wakeupWriteFD
        let wRead = wakeupReadFD
        let hFD = hostFD
        let activeRelay = relay
        wakeupWriteFD = -1
        wakeupReadFD = -1
        hostFD = -1
        lock.unlock()

        // Wake both the guest-to-relay `poll` loop and any blocked relay `receiveFrame()` first.
        if wWrite >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wWrite, &byte, 1)
            Darwin.close(wWrite)
        }
        activeRelay?.disconnect()

        if wasRunning {
            ioQueue.sync {}
            relayReceiveQueue.sync {}
        }
        if wRead >= 0 {
            Darwin.close(wRead)
        }
        if hFD >= 0 {
            Darwin.close(hFD)
        }
    }

    deinit {
        stop()
    }

    private func recordDrop(_ reason: UserspacePacketDropReason) {
        lock.lock()
        droppedCount += 1
        dropReasons[reason, default: 0] += 1
        lock.unlock()
    }

    @discardableResult
    private static func writeDatagram(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while true {
                let n = Darwin.write(fd, base, raw.count)
                if n < 0 && errno == EINTR { continue }
                return n == raw.count
            }
        }
    }
}
