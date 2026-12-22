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

/// Outbound egress routing policy for multi-tenant & Tier 2 macOS VMs (`egress_policy` on the wire).
///
/// The userspace `VZFileHandleNetworkDeviceAttachment` packet filter (blocking RFC1918, loopback,
/// link-local, cloud metadata `169.254.169.254`, mDNS/SSDP, and SMTP 25/465/587) runs
/// **unconditionally** across all egress policies — host `vmnet` NAT (`VZNATNetworkDeviceAttachment`)
/// is never used as a fallback.
enum EgressPolicy: String, Codable, Sendable, Equatable, CaseIterable {
    /// Mandatory default: all allowed public traffic exits strictly via Ditto's Egress Relay;
    /// zero host/home-IP exposure.
    case dittoRelay = "ditto_relay"

    /// Reserved future KYC-gated premium opt-in SKU; fail-closed rejected today (cannot be
    /// enabled in `public_pool` or without server-signed KYC/attribution authorization).
    case directResidential = "direct_residential"

    /// Whether this policy is permitted to execute today without future KYC authorization.
    var isCurrentlyAuthorized: Bool {
        switch self {
        case .dittoRelay:
            return true
        case .directResidential:
            return false
        }
    }

    func validateForCurrentRuntime() throws {
        switch self {
        case .dittoRelay:
            return
        case .directResidential:
            throw MacOSVMError.securityPolicyViolation(
                "egress_policy 'direct_residential' is reserved for future KYC-gated authorization and is fail-closed rejected today"
            )
        }
    }
}

/// Supported egress tunnel providers for multi-tenant traffic routing.
enum EgressTunnelProvider: String, Codable, Sendable, Equatable, CaseIterable {
    case dittoRelay = "ditto-relay"
    case wireguard
    case custom
}

/// Virtualization.framework network attachment mode selected for a guest VM.
enum VMNetworkAttachmentKind: String, Codable, Sendable, Equatable {
    /// Air-gapped: zero network devices attached (`config.networkDevices = []`).
    case none = "none"
    /// Zero-LAN, zero-home-IP userspace bridge backed by `VZFileHandleNetworkDeviceAttachment`
    /// over an `AF_UNIX`/`SOCK_DGRAM` `socketpair` + mandatory fail-closed Ditto Egress Relay.
    case userspaceFileHandle = "userspace-file-handle"
    /// Legacy host `vmnet` NAT (`VZNATNetworkDeviceAttachment`) — forbidden for multi-tenant & Tier 2 VMs.
    case hostNAT = "host-nat"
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

    static let defaultDittoRelayEndpoint = "egress.ditto.network:443"

    /// Default mandatory Ditto Egress Relay configuration for self-hostable multi-tenant & Tier 2 VMs.
    static let defaultDittoRelay = EgressTunnelConfig(
        provider: .dittoRelay,
        interfaceName: "ditto0",
        endpoint: defaultDittoRelayEndpoint,
        publicKey: nil,
        allowedIPs: ["0.0.0.0/0", "::/0"],
        dnsServers: ["1.1.1.1", "9.9.9.9"],
        mtu: 1420,
        configPath: nil
    )

    init(
        provider: EgressTunnelProvider = .dittoRelay,
        interfaceName: String = "ditto0",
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
                "Invalid tunnel interface name '\(interfaceName)' (must match ^[a-z]{2,8}[0-9]{1,3}$ and not be loopback)"
            )
        }
        if provider == .dittoRelay {
            guard let endpoint, !endpoint.isEmpty, Self.isValidEndpoint(endpoint) else {
                throw MacOSVMError.networkIsolationFailed(
                    "Ditto Egress Relay requires a valid endpoint (host:port); fail-closed without fallback"
                )
            }
        } else if let endpoint, !endpoint.isEmpty {
            guard Self.isValidEndpoint(endpoint) else {
                throw MacOSVMError.networkIsolationFailed(
                    "Invalid tunnel endpoint '\(endpoint)' (expected host:port with port 1-65535 and no whitespace)"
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
        if let configPath, !configPath.isEmpty {
            guard configPath.hasPrefix("/"),
                  !configPath.contains("\0"),
                  !URL(fileURLWithPath: configPath).pathComponents.contains("..") else {
                throw MacOSVMError.networkIsolationFailed("Invalid egress_tunnel.config-path")
            }
        }
    }

    /// Strict BSD/macOS interface name validation (`^[a-z]{2,8}[0-9]{1,3}$`, rejecting loopback `lo*`)
    /// so untrusted config cannot inject pf keywords, shell metacharacters, or arbitrary interface expressions.
    static func isValidInterfaceName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 15 else { return false }
        guard !name.hasPrefix("lo") else { return false }
        return name.range(of: #"^[a-z]{2,8}[0-9]{1,3}$"#, options: .regularExpression) != nil
    }

    /// Validates `host:port` or `[ipv6]:port` endpoints with port in `1...65535` and zero whitespace/metacharacters.
    static func isValidEndpoint(_ endpoint: String) -> Bool {
        guard !endpoint.isEmpty,
              endpoint.utf8.count <= 255,
              !endpoint.contains(where: \.isWhitespace),
              !endpoint.hasPrefix("-") else {
            return false
        }
        guard let lastColon = endpoint.lastIndex(of: ":") else { return false }
        let hostPart = String(endpoint[..<lastColon])
        let portPart = String(endpoint[endpoint.index(after: lastColon)...])
        guard !portPart.isEmpty,
              portPart.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let port = Int(portPart),
              (1...65535).contains(port) else {
            return false
        }
        if hostPart.hasPrefix("[") && hostPart.hasSuffix("]") {
            let ipv6 = String(hostPart.dropFirst().dropLast())
            return isValidIPv6(ipv6)
        }
        if hostPart.contains(":") {
            // Unbracketed IPv6 or extra colon is ambiguous/invalid
            return false
        }
        if isValidIPv4(hostPart) {
            return true
        }
        // RFC 1123 hostname (labels of alnum/hyphen, no leading/trailing hyphen or dot)
        return hostPart.range(
            of: #"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$"#,
            options: .regularExpression
        ) != nil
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
    /// Attach guest NIC via `VZFileHandleNetworkDeviceAttachment` userspace bridge (zero root `pfctl`,
    /// zero host `vmnet` NAT) instead of `VZNATNetworkDeviceAttachment`. Mandatory for multi-tenant & Tier 2.
    var useUserspaceBridge: Bool
    /// Wire-level egress routing policy (`egress_policy`). Defaults to `.dittoRelay`;
    /// `.directResidential` is modeled for future KYC-gated opt-in and fail-closed rejected today.
    var egressPolicy: EgressPolicy

    enum CodingKeys: String, CodingKey {
        case mode
        case blockRFC1918
        case blockLinkLocal
        case blockMDNS
        case blockCGNAT
        case blockMulticast
        case guestBridgeInterface
        case egressTunnel
        case useUserspaceBridge
        case egressPolicy = "egress_policy"
    }

    static let defaultGuestBridge = "bridge100"

    /// Mandatory self-hostable default for Tier 2 & multi-tenant VMs: userspace
    /// `VZFileHandleNetworkDeviceAttachment` bridge routing strictly through Ditto Egress Relay.
    static let egressTunnelDefault = VMNetworkPolicy(
        mode: .egressTunnel,
        blockRFC1918: true,
        blockLinkLocal: true,
        blockMDNS: true,
        blockCGNAT: true,
        blockMulticast: true,
        guestBridgeInterface: defaultGuestBridge,
        egressTunnel: .defaultDittoRelay,
        useUserspaceBridge: true,
        egressPolicy: .dittoRelay
    )

    /// Legacy host-NAT + `pf` mode (rejected by multi-tenant & Tier 2 policy validation).
    static let isolatedDefault = VMNetworkPolicy(
        mode: .isolated,
        blockRFC1918: true,
        blockLinkLocal: true,
        blockMDNS: true,
        blockCGNAT: true,
        blockMulticast: true,
        guestBridgeInterface: defaultGuestBridge,
        egressTunnel: nil,
        useUserspaceBridge: false,
        egressPolicy: .dittoRelay
    )

    static let airGapped = VMNetworkPolicy(
        mode: .none,
        blockRFC1918: true,
        blockLinkLocal: true,
        blockMDNS: true,
        blockCGNAT: true,
        blockMulticast: true,
        guestBridgeInterface: defaultGuestBridge,
        egressTunnel: nil,
        useUserspaceBridge: false,
        egressPolicy: .dittoRelay
    )

    /// Effective Virtualization.framework network device attachment kind.
    var attachmentKind: VMNetworkAttachmentKind {
        switch mode {
        case .none:
            return .none
        case .egressTunnel:
            return useUserspaceBridge ? .userspaceFileHandle : .hostNAT
        case .isolated:
            return .hostNAT
        }
    }

    init(
        mode: VMNetworkMode = .egressTunnel,
        blockRFC1918: Bool = true,
        blockLinkLocal: Bool = true,
        blockMDNS: Bool = true,
        blockCGNAT: Bool = true,
        blockMulticast: Bool = true,
        guestBridgeInterface: String = VMNetworkPolicy.defaultGuestBridge,
        egressTunnel: EgressTunnelConfig? = nil,
        useUserspaceBridge: Bool? = nil,
        egressPolicy: EgressPolicy = .dittoRelay
    ) {
        self.mode = mode
        self.blockRFC1918 = blockRFC1918
        self.blockLinkLocal = blockLinkLocal
        self.blockMDNS = blockMDNS
        self.blockCGNAT = blockCGNAT
        self.blockMulticast = blockMulticast
        self.guestBridgeInterface = guestBridgeInterface
        self.egressTunnel = egressTunnel
        self.useUserspaceBridge = useUserspaceBridge ?? (mode == .egressTunnel)
        self.egressPolicy = egressPolicy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedMode = try c.decodeIfPresent(VMNetworkMode.self, forKey: .mode) ?? .egressTunnel
        mode = decodedMode
        blockRFC1918 = try c.decodeIfPresent(Bool.self, forKey: .blockRFC1918) ?? true
        blockLinkLocal = try c.decodeIfPresent(Bool.self, forKey: .blockLinkLocal) ?? true
        blockMDNS = try c.decodeIfPresent(Bool.self, forKey: .blockMDNS) ?? true
        blockCGNAT = try c.decodeIfPresent(Bool.self, forKey: .blockCGNAT) ?? true
        blockMulticast = try c.decodeIfPresent(Bool.self, forKey: .blockMulticast) ?? true
        guestBridgeInterface = try c.decodeIfPresent(String.self, forKey: .guestBridgeInterface) ?? Self.defaultGuestBridge
        egressTunnel = try c.decodeIfPresent(EgressTunnelConfig.self, forKey: .egressTunnel)
        useUserspaceBridge = try c.decodeIfPresent(Bool.self, forKey: .useUserspaceBridge) ?? (decodedMode == .egressTunnel)
        egressPolicy = try c.decodeIfPresent(EgressPolicy.self, forKey: .egressPolicy) ?? .dittoRelay
    }

    func validate() throws {
        try egressPolicy.validateForCurrentRuntime()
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
        "0.0.0.0/8",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "::/128",
        "::1/128",
        "::ffff:0:0/96",
        "fe80::/10"
    ]

    static let mdnsAddresses = [
        "224.0.0.251/32",
        "ff02::fb/128"
    ]

    /// Strict validation for `pf` anchor names to prevent argument/rule injection.
    static func isValidAnchorName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 128, !name.contains("..") else { return false }
        return name.range(of: #"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)?$"#, options: .regularExpression) != nil
    }

    /// Renders a `pf` anchor ruleset for the given `VMNetworkPolicy`.
    /// Returns an empty ruleset comment when `mode == .none` (no guest NIC attached).
    static func generateRules(for policy: VMNetworkPolicy, vmID: UUID? = nil) throws -> String {
        try policy.validate()
        guard isValidAnchorName(anchorName) else {
            throw MacOSVMError.networkIsolationFailed("Invalid pf anchor name '\(anchorName)'")
        }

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
        if policy.mode == .egressTunnel, let tunnel = policy.egressTunnel, !tunnel.dnsServers.isEmpty {
            lines.append("table <mac_runner_tunnel_dns> const { \(tunnel.dnsServers.joined(separator: ", ")) }")
        }
        lines.append("")
        lines.append("# Block guest-to-host LAN, RFC1918, CGNAT, multicast, link-local, IPv4-mapped IPv6, and loopback scanning")
        lines.append("block drop in quick on \(iface) from any to <mac_runner_blocked_lan>")
        lines.append("# Block guest access to any IP assigned directly to the host (including public/bridge IPs)")
        lines.append("block drop in quick on \(iface) from any to (self)")

        if policy.blockMDNS {
            lines.append("# Block mDNS / Bonjour discovery on UDP 5353")
            lines.append("block drop in quick on \(iface) proto udp from any to any port 5353")
        }

        if policy.mode == .egressTunnel, let tunnel = policy.egressTunnel {
            lines.append("")
            if !tunnel.dnsServers.isEmpty {
                lines.append("# Prevent DNS leaks outside configured tunnel DNS servers")
                lines.append("block drop in quick on \(iface) proto { tcp, udp } from any to !<mac_runner_tunnel_dns> port 53")
                lines.append("block drop in quick on \(iface) proto { tcp, udp } from any to !<mac_runner_tunnel_dns> port 853")
            }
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
    private static let pfctlTimeoutSeconds: TimeInterval = 10.0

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
        process.environment = ProcessExecutor.minimalSystemEnvironment

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = outPipe

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        let inPipe: Pipe?
        if stdin != nil {
            let p = Pipe()
            process.standardInput = p
            inPipe = p
        } else {
            inPipe = nil
        }

        try process.run()

        // Drain stdout/stderr concurrently to avoid 64KB pipe deadlock.
        let outputBox = PfctlOutputBox()
        let drained = DispatchSemaphore(value: 0)
        let readHandle = outPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            outputBox.set(readHandle.readDataToEndOfFile())
            drained.signal()
        }

        if let stdin, let inPipe {
            if let data = stdin.data(using: .utf8) {
                try? inPipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? inPipe.fileHandleForWriting.close()
        }

        if finished.wait(timeout: .now() + Self.pfctlTimeoutSeconds) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1.0) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1.0)
            }
            _ = drained.wait(timeout: .now() + 1.0)
            return (-1, "pfctl timed out after \(Self.pfctlTimeoutSeconds)s")
        }

        _ = drained.wait(timeout: .now() + 2.0)
        let output = String(decoding: outputBox.get(), as: UTF8.self)
        return (process.terminationStatus, output)
    }
}

private final class PfctlOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ newData: Data) { lock.lock(); data = newData; lock.unlock() }
    func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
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

        // Air-gapped (.none) and userspace VZFileHandleNetworkDeviceAttachment bridge require
        // ZERO root pfctl privileges — packet-level filtering and fail-closed relay routing
        // happen directly in userspace inside UserspaceNetworkBridge.
        guard policy.mode != .none, policy.attachmentKind != .userspaceFileHandle, !dryRun else {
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
        guard PacketFilterRuleGenerator.isValidAnchorName(anchor) else {
            throw MacOSVMError.networkIsolationFailed("Invalid per-VM pf anchor '\(anchor)'")
        }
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

        if let previous, previous.mode != .none, previous.attachmentKind != .userspaceFileHandle {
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
    /// Strictly validates token format to prevent flag injection into `pfctl -X`.
    static func parsePfEnableToken(from output: String) -> String? {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("token"),
               let colon = trimmed.firstIndex(of: ":") {
                let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty,
                   !value.hasPrefix("-"),
                   value.count <= 64,
                   value.range(of: #"^[0-9A-Za-z_]+$"#, options: .regularExpression) != nil {
                    return value
                }
            }
        }
        return nil
    }
}
