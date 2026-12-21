import Darwin
import Foundation

/// Guest VM network isolation mode.
enum VMNetworkMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Default multi-tenant mode: guest has outbound internet via NAT/vmnet,
    /// while host LAN, RFC1918 private networks, link-local, loopback, and mDNS
    /// are blocked by Packet Filter (`pf`) rules.
    case isolated

    /// Routes guest outbound traffic through a configured WireGuard or custom
    /// egress tunnel interface so third-party workloads never exit via the
    /// host's residential IP, while still blocking host LAN / RFC1918 / mDNS.
    case egressTunnel = "egress-tunnel"

    /// Fully air-gapped: no network interface is attached to the guest VM.
    case none
}

/// Supported egress tunnel providers for multi-tenant traffic routing.
enum EgressTunnelProvider: String, Codable, Sendable, Equatable, CaseIterable {
    case wireguard
    case custom
}

/// Pluggable WireGuard / tunnel egress configuration (`egress_tunnel` in `.mac-runner.yml` / VM profile).
struct EgressTunnelConfig: Codable, Sendable, Equatable {
    var provider: EgressTunnelProvider
    /// Host tunnel interface name (e.g. `utun4`, `wg0`).
    var interfaceName: String
    /// Remote relay endpoint (`host:port`, e.g. `relay.example.net:51820`).
    var endpoint: String?
    /// WireGuard peer public key (base64, optional when managed externally via `configPath`).
    var publicKey: String?
    /// Allowed egress CIDRs routed through the tunnel (default `["0.0.0.0/0", "::/0"]`).
    var allowedIPs: [String]
    /// DNS servers advertised or enforced for tunneled traffic.
    var dnsServers: [String]
    /// Optional MTU override (1280...1500).
    var mtu: Int?
    /// Optional path to a WireGuard `.conf` or external tunnel configuration file.
    var configPath: String?

    enum CodingKeys: String, CodingKey {
        case provider
        case interfaceName = "interface"
        case endpoint
        case publicKey = "public-key"
        case allowedIPs = "allowed-ips"
        case dnsServers = "dns"
        case mtu
        case configPath = "config-path"
    }

    init(
        provider: EgressTunnelProvider = .wireguard,
        interfaceName: String,
        endpoint: String? = nil,
        publicKey: String? = nil,
        allowedIPs: [String] = ["0.0.0.0/0", "::/0"],
        dnsServers: [String] = ["1.1.1.1", "9.9.9.9"],
        mtu: Int? = nil,
        configPath: String? = nil
    ) {
        self.provider = provider
        self.interfaceName = interfaceName
        self.endpoint = endpoint
        self.publicKey = publicKey
        self.allowedIPs = allowedIPs
        self.dnsServers = dnsServers
        self.mtu = mtu
        self.configPath = configPath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decodeIfPresent(EgressTunnelProvider.self, forKey: .provider) ?? .wireguard
        interfaceName = try container.decode(String.self, forKey: .interfaceName)
        endpoint = try container.decodeIfPresent(String.self, forKey: .endpoint)
        publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey)
        allowedIPs = try container.decodeIfPresent([String].self, forKey: .allowedIPs) ?? ["0.0.0.0/0", "::/0"]
        dnsServers = try container.decodeIfPresent([String].self, forKey: .dnsServers) ?? ["1.1.1.1", "9.9.9.9"]
        mtu = try container.decodeIfPresent(Int.self, forKey: .mtu)
        configPath = try container.decodeIfPresent(String.self, forKey: .configPath)
    }

    func validate() throws {
        guard Self.isValidInterfaceName(interfaceName) else {
            throw MacOSVMError.networkIsolationFailed(
                "Invalid tunnel interface name '\(interfaceName)' (must be 1-15 characters matching ^[A-Za-z][A-Za-z0-9._-]*$)"
            )
        }
        if let endpoint, !endpoint.isEmpty {
            guard Self.isValidEndpoint(endpoint) else {
                throw MacOSVMError.networkIsolationFailed(
                    "Invalid tunnel endpoint '\(endpoint)' (expected host:port without whitespace)"
                )
            }
        }
        if let mtu, !(1280...1500).contains(mtu) {
            throw MacOSVMError.networkIsolationFailed("Tunnel MTU \(mtu) must be between 1280 and 1500")
        }
        for cidr in allowedIPs {
            guard Self.isValidCIDR(cidr) else {
                throw MacOSVMError.networkIsolationFailed("Invalid CIDR '\(cidr)' in egress_tunnel.allowed-ips")
            }
        }
        for dns in dnsServers {
            guard Self.isValidIPAddress(dns) else {
                throw MacOSVMError.networkIsolationFailed("Invalid DNS IP '\(dns)' in egress_tunnel.dns")
            }
        }
    }

    static func isValidInterfaceName(_ name: String) -> Bool {
        // Darwin IFNAMSIZ is 16 bytes including the trailing NUL, so names are at most 15 chars.
        !name.isEmpty && name.count <= 15 &&
            name.range(of: #"^[A-Za-z][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    static func isValidEndpoint(_ endpoint: String) -> Bool {
        guard !endpoint.contains(where: \.isWhitespace) else { return false }
        return endpoint.range(of: #"^[A-Za-z0-9.\[\]:-]+:[0-9]{1,5}$"#, options: .regularExpression) != nil
    }

    static func isValidCIDR(_ cidr: String) -> Bool {
        let parts = cidr.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let prefix = Int(parts[1]),
              prefix >= 0 else {
            return false
        }
        let address = String(parts[0])
        if address.contains(":") {
            return prefix <= 128 && isValidIPv6(address)
        } else {
            return prefix <= 32 && isValidIPv4(address)
        }
    }

    static func isValidIPAddress(_ ip: String) -> Bool {
        ip.contains(":") ? isValidIPv6(ip) : isValidIPv4(ip)
    }

    private static func isValidIPv4(_ address: String) -> Bool {
        var addr = in_addr()
        return address.withCString { inet_pton(AF_INET, $0, &addr) } == 1
    }

    private static func isValidIPv6(_ address: String) -> Bool {
        var addr = in6_addr()
        return address.withCString { inet_pton(AF_INET6, $0, &addr) } == 1
    }
}

/// Host-safe network isolation policy attached to a macOS VM lease.
struct VMNetworkPolicy: Codable, Sendable, Equatable {
    var mode: VMNetworkMode
    /// Block guest access to RFC1918 private IPv4 ranges (10/8, 172.16/12, 192.168/16) and IPv6 ULA (fc00::/7).
    var blockRFC1918: Bool
    /// Block link-local (169.254/16, fe80::/10) and loopback (127/8, ::1).
    var blockLinkLocal: Bool
    /// Block mDNS / Bonjour discovery (224.0.0.251, ff02::fb, UDP/5353).
    var blockMDNS: Bool
    /// Block RFC6598 CGNAT shared address space (100.64.0.0/10 — Tailscale/ISP carrier NAT).
    var blockCGNAT: Bool
    /// Block IPv4/IPv6 multicast ranges (224.0.0.0/4, ff00::/8).
    var blockMulticast: Bool
    /// Optional bridge/vmnet interface name on the host (defaults to `bridge100`).
    var guestBridgeInterface: String
    /// Pluggable egress tunnel configuration (required when `mode == .egressTunnel`).
    var egressTunnel: EgressTunnelConfig?

    static let defaultGuestBridge = "bridge100"

    static let isolatedDefault = VMNetworkPolicy(
        mode: .isolated,
        blockRFC1918: true,
        blockLinkLocal: true,
        blockMDNS: true,
        blockCGNAT: true,
        blockMulticast: true,
        guestBridgeInterface: defaultGuestBridge,
        egressTunnel: nil
    )

    static let airGapped = VMNetworkPolicy(
        mode: .none,
        blockRFC1918: true,
        blockLinkLocal: true,
        blockMDNS: true,
        blockCGNAT: true,
        blockMulticast: true,
        guestBridgeInterface: defaultGuestBridge,
        egressTunnel: nil
    )

    init(
        mode: VMNetworkMode = .isolated,
        blockRFC1918: Bool = true,
        blockLinkLocal: Bool = true,
        blockMDNS: Bool = true,
        blockCGNAT: Bool = true,
        blockMulticast: Bool = true,
        guestBridgeInterface: String = VMNetworkPolicy.defaultGuestBridge,
        egressTunnel: EgressTunnelConfig? = nil
    ) {
        self.mode = mode
        self.blockRFC1918 = blockRFC1918
        self.blockLinkLocal = blockLinkLocal
        self.blockMDNS = blockMDNS
        self.blockCGNAT = blockCGNAT
        self.blockMulticast = blockMulticast
        self.guestBridgeInterface = guestBridgeInterface
        self.egressTunnel = egressTunnel
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(VMNetworkMode.self, forKey: .mode) ?? .isolated
        blockRFC1918 = try c.decodeIfPresent(Bool.self, forKey: .blockRFC1918) ?? true
        blockLinkLocal = try c.decodeIfPresent(Bool.self, forKey: .blockLinkLocal) ?? true
        blockMDNS = try c.decodeIfPresent(Bool.self, forKey: .blockMDNS) ?? true
        blockCGNAT = try c.decodeIfPresent(Bool.self, forKey: .blockCGNAT) ?? true
        blockMulticast = try c.decodeIfPresent(Bool.self, forKey: .blockMulticast) ?? true
        guestBridgeInterface = try c.decodeIfPresent(String.self, forKey: .guestBridgeInterface) ?? Self.defaultGuestBridge
        egressTunnel = try c.decodeIfPresent(EgressTunnelConfig.self, forKey: .egressTunnel)
    }

    func validate() throws {
        guard EgressTunnelConfig.isValidInterfaceName(guestBridgeInterface) else {
            throw MacOSVMError.networkIsolationFailed("Invalid guest bridge interface '\(guestBridgeInterface)'")
        }
        if mode == .isolated || mode == .egressTunnel {
            guard blockRFC1918 && blockLinkLocal && blockMDNS && blockCGNAT && blockMulticast else {
                throw MacOSVMError.securityPolicyViolation(
                    "Multi-tenant VM network policy must block RFC1918, CGNAT, multicast, link-local, and mDNS traffic"
                )
            }
        }
        if mode == .egressTunnel {
            guard let tunnel = egressTunnel else {
                throw MacOSVMError.networkIsolationFailed("mode 'egress-tunnel' requires an egressTunnel configuration")
            }
            try tunnel.validate()
        } else if let tunnel = egressTunnel {
            try tunnel.validate()
        }
    }
}

/// Generates deterministic macOS Packet Filter (`pf`) anchor rules that prevent
/// guest VMs from scanning the host LAN, RFC1918 ranges, CGNAT (100.64.0.0/10),
/// multicast (224.0.0.0/4, ff00::/8), link-local services, or mDNS, and optionally
/// route outbound traffic through a configured egress tunnel.
enum PacketFilterRuleGenerator {
    static let anchorName = "com.mac-runner.vm-isolation"

    static let rfc1918CIDRs = [
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "fc00::/7"
    ]

    static let cgnatCIDRs = [
        "100.64.0.0/10"
    ]

    static let multicastCIDRs = [
        "224.0.0.0/4",
        "ff00::/8"
    ]

    static let linkLocalAndLoopbackCIDRs = [
        "127.0.0.0/8",
        "169.254.0.0/16",
        "::1/128",
        "fe80::/10"
    ]

    static let mdnsAddresses = [
        "224.0.0.251/32",
        "ff02::fb/128"
    ]

    /// Renders a `pf` anchor ruleset for the given `VMNetworkPolicy`.
    /// Returns an empty ruleset comment when `mode == .none` (no guest NIC attached).
    static func generateRules(for policy: VMNetworkPolicy, vmID: UUID? = nil) throws -> String {
        try policy.validate()

        var lines: [String] = [
            "# Generated by mac-runner host-safe network isolation",
            "# Anchor: \(anchorName)"
        ]
        if let vmID {
            lines.append("# VM: \(vmID.uuidString)")
        }

        guard policy.mode != .none else {
            lines.append("# Mode: none (air-gapped; no guest network interface attached)")
            return lines.joined(separator: "\n") + "\n"
        }

        let iface = policy.guestBridgeInterface
        var blockedCIDRs: [String] = []
        if policy.blockRFC1918 {
            blockedCIDRs.append(contentsOf: rfc1918CIDRs)
        }
        if policy.blockCGNAT {
            blockedCIDRs.append(contentsOf: cgnatCIDRs)
        }
        if policy.blockLinkLocal {
            blockedCIDRs.append(contentsOf: linkLocalAndLoopbackCIDRs)
        }
        if policy.blockMulticast {
            blockedCIDRs.append(contentsOf: multicastCIDRs)
        }
        if policy.blockMDNS {
            blockedCIDRs.append(contentsOf: mdnsAddresses)
        }

        lines.append("table <mac_runner_blocked_lan> const { \(blockedCIDRs.joined(separator: ", ")) }")
        lines.append("")
        lines.append("# Block guest-to-host LAN, RFC1918, CGNAT, multicast, link-local, and loopback scanning")
        lines.append("block drop in quick on \(iface) from any to <mac_runner_blocked_lan>")

        if policy.blockMDNS {
            lines.append("# Block mDNS / Bonjour discovery on UDP 5353")
            lines.append("block drop in quick on \(iface) proto udp from any to any port 5353")
        }

        if policy.mode == .egressTunnel, let tunnel = policy.egressTunnel {
            lines.append("")
            lines.append("# Route guest outbound egress through \(tunnel.provider.rawValue) tunnel (\(tunnel.interfaceName))")
            for cidr in tunnel.allowedIPs {
                let family = cidr.contains(":") ? "inet6" : "inet"
                lines.append("pass in quick on \(iface) route-to (\(tunnel.interfaceName)) \(family) from any to \(cidr) keep state")
            }
            lines.append("# Default deny any non-tunneled guest egress")
            lines.append("block drop in quick on \(iface) all")
        } else {
            lines.append("")
            lines.append("# Allow remaining non-LAN outbound internet traffic")
            lines.append("pass in quick on \(iface) from any to !<mac_runner_blocked_lan> keep state")
        }

        return lines.joined(separator: "\n") + "\n"
    }
}

/// Command runner abstraction so `NetworkIsolationService` can be thoroughly unit-tested
/// without invoking root `pfctl`.
protocol NetworkCommandExecuting: Sendable {
    func runPfctl(arguments: [String], stdin: String?) throws -> (exitCode: Int32, output: String)
}

struct SystemPfctlExecutor: NetworkCommandExecuting {
    func runPfctl(arguments: [String], stdin: String?) throws -> (exitCode: Int32, output: String) {
        let process = Process()
        if geteuid() == 0 {
            process.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            process.arguments = arguments
        } else {
            // Non-root callers require passwordless sudo for /sbin/pfctl.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-n", "/sbin/pfctl"] + arguments
        }

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = outPipe

        if let stdin {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            if let data = stdin.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            inPipe.fileHandleForWriting.closeFile()
        } else {
            try process.run()
        }

        process.waitUntilExit()
        let output = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    }
}

/// Applies and tears down host-safe `pf` isolation rules for ephemeral macOS VMs.
actor NetworkIsolationService {
    private let executor: any NetworkCommandExecuting
    private var activePolicies: [UUID: VMNetworkPolicy] = [:]
    private var pfEnableTokens: [UUID: String] = [:]

    init(executor: any NetworkCommandExecuting = SystemPfctlExecutor()) {
        self.executor = executor
    }

    /// Generates and applies `pf` anchor rules for a VM lease.
    /// Verifies that the main `pf` ruleset attaches `com.mac-runner.vm-isolation`
    /// and enables `pf` with a reference token (`pfctl -E`) so rules are actively enforced.
    /// Returns the rendered ruleset for inspection/logging.
    @discardableResult
    func applyPolicy(_ policy: VMNetworkPolicy, for vmID: UUID, dryRun: Bool = false) throws -> String {
        let rules = try PacketFilterRuleGenerator.generateRules(for: policy, vmID: vmID)

        guard policy.mode != .none, !dryRun else {
            activePolicies[vmID] = policy
            return rules
        }

        // 1. Verify the host's main pf ruleset evaluates our anchor.
        let anchorsResult = try executor.runPfctl(arguments: ["-s", "Anchors"], stdin: nil)
        guard anchorsResult.exitCode == 0 else {
            throw MacOSVMError.networkIsolationFailed(
                "pfctl -s Anchors failed (exit \(anchorsResult.exitCode)): \(anchorsResult.output.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
        let hasAnchor = anchorsResult.output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { $0 == PacketFilterRuleGenerator.anchorName || $0 == "\(PacketFilterRuleGenerator.anchorName)/*" }
        guard hasAnchor else {
            throw MacOSVMError.networkIsolationFailed(
                "Host pf ruleset does not attach anchor '\(PacketFilterRuleGenerator.anchorName)/*'. Add `anchor \"\(PacketFilterRuleGenerator.anchorName)/*\"` to /etc/pf.conf and reload pfctl before starting networked multi-tenant VMs."
            )
        }

        // 2. Enable pf with a reference-counted token so isolation is actively enforced.
        let enableResult = try executor.runPfctl(arguments: ["-E"], stdin: nil)
        guard enableResult.exitCode == 0 else {
            throw MacOSVMError.networkIsolationFailed(
                "pfctl -E failed (exit \(enableResult.exitCode)): \(enableResult.output.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
        let token = Self.parsePfEnableToken(from: enableResult.output)

        // 3. Load the per-VM anchor ruleset.
        let anchor = "\(PacketFilterRuleGenerator.anchorName)/\(vmID.uuidString)"
        let loadResult: (exitCode: Int32, output: String)
        do {
            loadResult = try executor.runPfctl(arguments: ["-a", anchor, "-f", "-"], stdin: rules)
        } catch {
            if let token {
                let release = try? executor.runPfctl(arguments: ["-X", token], stdin: nil)
                if release?.exitCode != 0 {
                    pfEnableTokens[vmID] = token
                }
            }
            throw error
        }
        guard loadResult.exitCode == 0 else {
            if let token {
                let release = try? executor.runPfctl(arguments: ["-X", token], stdin: nil)
                if release?.exitCode != 0 {
                    pfEnableTokens[vmID] = token
                }
            }
            throw MacOSVMError.networkIsolationFailed(
                "pfctl failed (exit \(loadResult.exitCode)): \(loadResult.output.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }

        activePolicies[vmID] = policy
        if let token {
            pfEnableTokens[vmID] = token
        }
        return rules
    }

    /// Flushes `pf` anchor rules and releases the `pfctl -E` reference token when a VM stops or is destroyed.
    /// Preserves pending state if either `pfctl` call fails so cleanup remains retryable.
    func removePolicy(for vmID: UUID, dryRun: Bool = false) throws {
        let previous = activePolicies[vmID]
        let token = pfEnableTokens[vmID]

        if dryRun {
            activePolicies.removeValue(forKey: vmID)
            pfEnableTokens.removeValue(forKey: vmID)
            return
        }

        if let previous, previous.mode != .none {
            let anchor = "\(PacketFilterRuleGenerator.anchorName)/\(vmID.uuidString)"
            let result = try executor.runPfctl(arguments: ["-a", anchor, "-F", "all"], stdin: nil)
            guard result.exitCode == 0 else {
                throw MacOSVMError.networkIsolationFailed(
                    "pfctl flush failed (exit \(result.exitCode)): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))"
                )
            }
            activePolicies.removeValue(forKey: vmID)
        } else {
            activePolicies.removeValue(forKey: vmID)
        }

        if let token {
            let releaseResult = try executor.runPfctl(arguments: ["-X", token], stdin: nil)
            guard releaseResult.exitCode == 0 else {
                throw MacOSVMError.networkIsolationFailed(
                    "pfctl -X token release failed (exit \(releaseResult.exitCode)): \(releaseResult.output.trimmingCharacters(in: .whitespacesAndNewlines))"
                )
            }
            pfEnableTokens.removeValue(forKey: vmID)
        }
    }

    func activePolicy(for vmID: UUID) -> VMNetworkPolicy? {
        activePolicies[vmID]
    }

    /// Extracts the reference token printed by `pfctl -E` (e.g. `Token : 1234567890`).
    static func parsePfEnableToken(from output: String) -> String? {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("token"),
               let colon = trimmed.firstIndex(of: ":") {
                let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }
}
