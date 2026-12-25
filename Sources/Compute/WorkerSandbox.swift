import Darwin
import Foundation

/// Errors thrown while configuring, generating, or launching a Seatbelt-sandboxed worker.
enum WorkerSandboxError: LocalizedError, Equatable {
    case invalidPath(String)
    case invalidServiceUser(String)
    case invalidEndpoint(String)
    case profileWriteFailed(String)
    case sandboxExecUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidPath(let msg):
            return "Invalid sandbox path: \(msg)"
        case .invalidServiceUser(let msg):
            return "Invalid unprivileged worker service user: \(msg)"
        case .invalidEndpoint(let msg):
            return "Invalid sandbox network endpoint: \(msg)"
        case .profileWriteFailed(let msg):
            return "Failed to write Seatbelt sandbox profile: \(msg)"
        case .sandboxExecUnavailable:
            return "/usr/bin/sandbox-exec is not available on this system"
        }
    }
}

/// Configuration for generating a strict, auditable macOS Seatbelt (`.sb`) profile
/// and unprivileged `_dittocompute` LaunchDaemon bundle.
struct WorkerSandboxConfig: Codable, Sendable, Equatable {
    static let defaultServiceUser = "_dittocompute"
    static let defaultLeaseDataRoot = "/var/lib/ditto-compute/leases"
    static let defaultEgressRelayEndpoint = EgressTunnelConfig.defaultDittoRelayEndpoint
    static let defaultControlPlaneEndpoint = "api.ditto.network:443"
    static let defaultDaemonLabel = "com.ditto.compute.worker"
    static let defaultBinaryPath = "/usr/local/bin/mac-runner"
    static let defaultProfilePath = "/Library/Application Support/DittoCompute/worker.sb"

    /// Dedicated lease data root directory where the worker has read/write permission.
    /// Must NEVER reside inside `/Users` or `/Volumes`.
    var leaseDataRoot: String
    /// Dedicated unprivileged service username (default `_dittocompute`).
    var serviceUser: String
    /// Configured Ditto Egress Relay endpoint (`host:port` or `ip:port`).
    var egressRelayEndpoint: String
    /// Configured Ditto control-plane HTTPS endpoint (`host:port` or `ip:port`).
    var controlPlaneEndpoint: String
    /// Optional explicit binary path allowed for `process-exec` (e.g. `/usr/local/bin/mac-runner`).
    var workerBinaryPath: String?
    /// Whether to permit loopback (`127.0.0.1`) socket IPC (for local sidecar integration).
    var allowLoopbackIPC: Bool

    init(
        leaseDataRoot: String = WorkerSandboxConfig.defaultLeaseDataRoot,
        serviceUser: String = WorkerSandboxConfig.defaultServiceUser,
        egressRelayEndpoint: String = WorkerSandboxConfig.defaultEgressRelayEndpoint,
        controlPlaneEndpoint: String = WorkerSandboxConfig.defaultControlPlaneEndpoint,
        workerBinaryPath: String? = WorkerSandboxConfig.defaultBinaryPath,
        allowLoopbackIPC: Bool = false
    ) {
        self.leaseDataRoot = leaseDataRoot
        self.serviceUser = serviceUser
        self.egressRelayEndpoint = egressRelayEndpoint
        self.controlPlaneEndpoint = controlPlaneEndpoint
        self.workerBinaryPath = workerBinaryPath
        self.allowLoopbackIPC = allowLoopbackIPC
    }

    func validate() throws {
        try WorkerSandbox.validateSandboxPath(leaseDataRoot, label: "leaseDataRoot", forbidUserHomes: true)
        guard WorkerSandbox.isValidServiceUser(serviceUser) else {
            throw WorkerSandboxError.invalidServiceUser(
                "Service user '\(serviceUser)' must be a valid non-root macOS system account name (e.g. _dittocompute)"
            )
        }
        guard EgressTunnelConfig.isValidEndpoint(egressRelayEndpoint) else {
            throw WorkerSandboxError.invalidEndpoint("Invalid egressRelayEndpoint '\(egressRelayEndpoint)'")
        }
        guard EgressTunnelConfig.isValidEndpoint(controlPlaneEndpoint) else {
            throw WorkerSandboxError.invalidEndpoint("Invalid controlPlaneEndpoint '\(controlPlaneEndpoint)'")
        }
        if let workerBinaryPath, !workerBinaryPath.isEmpty {
            try WorkerSandbox.validateSandboxPath(workerBinaryPath, label: "workerBinaryPath", forbidUserHomes: false)
        }
    }
}

/// Generated LaunchDaemon + `_dittocompute` service account + Seatbelt profile artifacts
/// emitted by `mac-runner install-daemon --user _dittocompute`.
struct WorkerDaemonBundle: Codable, Sendable, Equatable {
    var serviceUser: String
    var daemonLabel: String
    var leaseDataRoot: String
    var seatbeltProfilePath: String
    var launchDaemonPlistPath: String
    var pfEgressAnchorPath: String
    var seatbeltProfile: String
    var launchDaemonPlist: String
    var pfEgressRules: String
    var setupScript: String
}

/// Generates and enforces strict macOS Seatbelt (`.sb`) containment for VM worker processes,
/// plus `_dittocompute` unprivileged service account / LaunchDaemon provisioning.
enum WorkerSandbox {
    private typealias SandboxCheckFn = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32

    static let sandboxExecPath = "/usr/bin/sandbox-exec"

    /// Validates an unprivileged system/service username (must not be `root`, must match strict POSIX rules).
    static func isValidServiceUser(_ username: String) -> Bool {
        guard UserIsolationService.isValidUsername(username),
              username != "root",
              username != "admin",
              username != "wheel" else {
            return false
        }
        return true
    }

    /// Validates paths interpolated into SBPL, plist, or shell scripts to prevent quoting/injection/traversal.
    static func validateSandboxPath(_ path: String, label: String, forbidUserHomes: Bool) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.hasPrefix("/"),
              trimmed != "/",
              !trimmed.contains("\0"),
              !trimmed.contains("\""),
              !trimmed.contains("'"),
              !trimmed.contains("\\"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains("("),
              !trimmed.contains(")"),
              !URL(fileURLWithPath: trimmed).pathComponents.contains("..") else {
            throw WorkerSandboxError.invalidPath("\(label) '\(path)' must be a clean absolute path without quotes, apostrophes, parentheses, or '..'")
        }
        let canonical = canonicalPath(trimmed)
        if forbidUserHomes {
            if canonical == "/Users" || canonical.hasPrefix("/Users/") ||
                canonical == "/Volumes" || canonical.hasPrefix("/Volumes/") {
                throw WorkerSandboxError.invalidPath(
                    "\(label) '\(canonical)' must never reside inside /Users or /Volumes"
                )
            }
        }
    }

    /// Canonicalizes symlinks (important on macOS where `/var -> /private/var` and `/tmp -> /private/tmp`)
    /// so Seatbelt `(subpath ...)` rules match kernel vnode paths accurately.
    static func canonicalPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().path
        // If leaf doesn't exist yet, resolve existing parent prefix so /var/... -> /private/var/...
        if resolved == url.path {
            if resolved.hasPrefix("/var/") {
                return "/private" + resolved
            }
            if resolved.hasPrefix("/tmp/") || resolved == "/tmp" {
                return "/private" + resolved
            }
        }
        return resolved
    }

    // MARK: - Seatbelt (.sb) Profile Generator

    /// Generates an auditable `(version 1) (deny default)` macOS Seatbelt profile for the VM worker.
    ///
    /// Guarantees:
    /// - `(deny default)` baseline
    /// - Read/write strictly limited to `config.leaseDataRoot` (canonicalized) and `/dev/null`
    /// - Read-only access to required macOS runtime & Virtualization.framework paths (`/System/Library`, `/usr/lib`, etc.)
    /// - Mach lookups scoped to Virtualization.framework, Secure Enclave, Security, and core system logging
    /// - Explicit denies on `/Users` (all user home dirs: `~/.aws`, `~/.ssh`, `~/.config`, Keychains, browsers),
    ///   `/Volumes`, `/Applications` writes, and `LaunchAgents`/`LaunchDaemons` writes
    /// - Outbound network sockets denied by default except `AF_UNIX` IPC (for `VZFileHandleNetworkDeviceAttachment`
    ///   `socketpair`) and TCP sockets scoped to `localhost:<port>` (for loopback endpoints) or `*:<port>` (for
    ///   remote endpoints, because macOS Seatbelt's SBPL compiler only accepts `localhost` or `*` in `(remote tcp ...)`).
    ///   Destination IP/host pinning for non-loopback endpoints is enforced at the kernel packet filter layer by the
    ///   companion UID-scoped `pf` anchor (`generateWorkerPFEgressRules`, installed by `generateDaemonBundle`), or by
    ///   routing through a local loopback egress proxy (`127.0.0.1:<port>` / `localhost:<port>`).
    static func generateSeatbeltProfile(config: WorkerSandboxConfig = WorkerSandboxConfig()) throws -> String {
        try config.validate()

        let rawRoot = URL(fileURLWithPath: config.leaseDataRoot).standardizedFileURL.path
        let canonRoot = canonicalPath(rawRoot)

        let relayRule = try renderRemoteSocketRule(endpoint: config.egressRelayEndpoint, label: "Ditto Egress Relay")
        let controlRule = try renderRemoteSocketRule(endpoint: config.controlPlaneEndpoint, label: "Ditto Control Plane HTTPS")

        // Build minimal parent metadata traversal literals for the lease root (never touching /Users).
        var ancestorLiterals: [String] = []
        var cursor = URL(fileURLWithPath: canonRoot).deletingLastPathComponent().path
        while cursor != "/" && !cursor.isEmpty {
            if cursor != "/Users" && !cursor.hasPrefix("/Users/") &&
                cursor != "/Volumes" && !cursor.hasPrefix("/Volumes/") {
                ancestorLiterals.append(cursor)
            }
            let next = URL(fileURLWithPath: cursor).deletingLastPathComponent().path
            if next == cursor { break }
            cursor = next
        }
        let uniqueAncestors = Array(Set(ancestorLiterals)).sorted()

        var lines: [String] = [
            ";; mac-runner Self-Hostable Mac VM Worker Seatbelt Profile",
            ";; Service user: \(config.serviceUser)",
            ";; Lease data root: \(canonRoot)",
            ";; Egress relay: \(config.egressRelayEndpoint)",
            ";; Control plane: \(config.controlPlaneEndpoint)",
            "(version 1)",
            "(deny default)",
            "",
            ";; Process lifecycle & basic kernel metadata",
            "(allow process-fork)",
            "(allow signal (target self))",
            "(allow sysctl-read)",
            "(allow process-info-pidinfo (target self))",
            "(allow process-info-setcontrol (target self))",
            "",
            ";; Permit executing system binaries and the mac-runner worker binary only",
            "(allow process-exec",
            "    (subpath \"/bin\")",
            "    (subpath \"/usr/bin\")",
            "    (subpath \"/usr/libexec\")",
            "    (subpath \"/System/Library\")"
        ]

        if let binPath = config.workerBinaryPath, !binPath.isEmpty {
            let canonBin = canonicalPath(binPath)
            lines.append("    (literal \"\(canonBin)\")")
            if canonBin != binPath {
                lines.append("    (literal \"\(binPath)\")")
            }
        }
        lines.append(")")
        lines.append("")

        lines.append(";; Minimal directory metadata traversal for system runtime, dyld Cryptexes, and lease root ancestors")
        let staticMetadataLiterals = [
            "/",
            "/private",
            "/private/var",
            "/var",
            "/private/tmp",
            "/tmp",
            "/System",
            "/System/Cryptexes",
            "/System/Volumes",
            "/System/Volumes/Preboot",
            "/System/Volumes/Preboot/Cryptexes",
            "/usr",
            "/Library"
        ]
        let staticMetadataSet = Set(staticMetadataLiterals)
        lines.append("(allow file-read-metadata")
        for literal in staticMetadataLiterals {
            lines.append("    (literal \"\(literal)\")")
        }
        for ancestor in uniqueAncestors where !staticMetadataSet.contains(ancestor) {
            lines.append("    (literal \"\(ancestor)\")")
        }
        lines.append(")")
        lines.append("")

        lines.append(";; Read-only access to required macOS runtime, dyld Cryptexes, and Virtualization.framework")
        lines.append("(allow file-read*")
        lines.append("    (literal \"/\")")
        lines.append("    (subpath \"/System/Library\")")
        lines.append("    (subpath \"/System/Cryptexes\")")
        lines.append("    (subpath \"/System/Volumes/Preboot/Cryptexes\")")
        lines.append("    (subpath \"/usr/lib\")")
        lines.append("    (subpath \"/usr/share\")")
        lines.append("    (subpath \"/bin\")")
        lines.append("    (subpath \"/usr/bin\")")
        lines.append("    (subpath \"/usr/libexec\")")
        lines.append("    (subpath \"/Library/Apple\")")
        lines.append("    (subpath \"/Library/Preferences/Logging\")")
        lines.append("    (subpath \"/private/var/db/timezone\")")
        lines.append("    (literal \"/dev/null\")")
        lines.append("    (literal \"/dev/zero\")")
        lines.append("    (literal \"/dev/random\")")
        lines.append("    (literal \"/dev/urandom\")")
        lines.append("    (literal \"/dev/dtracehelper\")")
        lines.append("    (literal \"/private/etc/localtime\")")
        lines.append("    (literal \"/private/etc/hosts\")")
        lines.append("    (literal \"/private/var/run/resolv.conf\")")
        lines.append("    (literal \"/private/var/select/sh\")")
        if let binPath = config.workerBinaryPath, !binPath.isEmpty {
            let canonBin = canonicalPath(binPath)
            lines.append("    (literal \"\(canonBin)\")")
            if canonBin != binPath {
                lines.append("    (literal \"\(binPath)\")")
            }
        }
        lines.append(")")
        lines.append("")

        lines.append(";; Permit dyld to map signed system frameworks, Cryptexes, and the worker binary")
        lines.append("(allow file-map-executable")
        lines.append("    (subpath \"/System/Library\")")
        lines.append("    (subpath \"/System/Cryptexes\")")
        lines.append("    (subpath \"/System/Volumes/Preboot/Cryptexes\")")
        lines.append("    (subpath \"/usr/lib\")")
        lines.append("    (subpath \"/Library/Apple\")")
        lines.append("    (subpath \"/bin\")")
        lines.append("    (subpath \"/usr/bin\")")
        lines.append("    (subpath \"/usr/libexec\")")
        if let binPath = config.workerBinaryPath, !binPath.isEmpty {
            let canonBin = canonicalPath(binPath)
            lines.append("    (literal \"\(canonBin)\")")
            if canonBin != binPath {
                lines.append("    (literal \"\(binPath)\")")
            }
        }
        lines.append(")")
        lines.append("")

        lines.append(";; Scoped read/write access STRICTLY inside the dedicated lease data root (and /dev/null)")
        lines.append("(allow file-read* file-write*")
        lines.append("    (subpath \"\(canonRoot)\")")
        if canonRoot != rawRoot {
            lines.append("    (subpath \"\(rawRoot)\")")
        }
        lines.append(")")
        lines.append(";; Worker identity key directory, kept outside the lease data root")
        lines.append("(allow file-read* file-write*")
        for path in pathSpellings(WorkerDaemon.defaultAttestationDirectory(leaseRoot: rawRoot).path) {
            lines.append("    (subpath \"\(path)\")")
        }
        lines.append(")")
        lines.append("(allow file-write* (literal \"/dev/null\") (literal \"/dev/zero\"))")
        lines.append("")

        lines.append(";; Mach IPC scoped to Virtualization.framework, Secure Enclave, Security & logging")
        lines.append("(allow mach-lookup")
        lines.append("    (global-name \"com.apple.Virtualization.VirtualMachine\")")
        lines.append("    (global-name \"com.apple.Virtualization.Installation\")")
        lines.append("    (global-name-prefix \"com.apple.virtualization\")")
        lines.append("    (global-name \"com.apple.SecurityServer\")")
        lines.append("    (global-name \"com.apple.securityd.xpc\")")
        lines.append("    (global-name \"com.apple.ctkd.token-client\")")
        lines.append("    (global-name \"com.apple.system.logger\")")
        lines.append("    (global-name \"com.apple.system.notification_center\")")
        lines.append("    (global-name \"com.apple.system.opendirectoryd.libinfo\")")
        lines.append("    (global-name \"com.apple.PowerManagement.control\")")
        lines.append(")")
        lines.append("")

        lines.append(";; Apple Silicon hypervisor & Metal IOKit user clients")
        lines.append("(allow iokit-open")
        lines.append("    (iokit-user-client-class \"AppleHVClient\")")
        lines.append("    (iokit-user-client-class \"AGXDeviceUserClient\")")
        lines.append("    (iokit-user-client-class \"IOSurfaceRootUserClient\")")
        lines.append("    (iokit-user-client-class \"RootDomainUserClient\")")
        lines.append(")")
        lines.append("")

        lines.append(";; Network containment: deny all by default; allow ONLY AF_UNIX socketpair IPC and TCP")
        lines.append(";; outbound scoped to localhost:<port> (loopback) or *:<port> (remote, per Apple Seatbelt")
        lines.append(";; SBPL syntax limits). Exact remote destination IP/host pinning is enforced by the companion")
        lines.append(";; UID-scoped pf anchor (/etc/pf.anchors/<label>) installed by generateDaemonBundle.")
        lines.append("(deny network*)")
        lines.append("(allow network-outbound (local unix))")
        lines.append("(allow network-inbound (local unix))")
        lines.append("(allow system-socket (socket-domain AF_UNIX))")
        lines.append("(allow system-socket (socket-domain AF_INET))")
        lines.append("(allow system-socket (socket-domain AF_INET6))")
        lines.append(relayRule)
        lines.append(controlRule)
        if config.allowLoopbackIPC {
            lines.append(";; Optional loopback IPC for authenticated sidecar communication")
            lines.append("(allow network-bind (local ip \"localhost:*\"))")
            lines.append("(allow network-inbound (local ip \"localhost:*\"))")
            lines.append("(allow network-outbound (remote ip \"localhost:*\"))")
        }
        lines.append("")

        lines.append(";; EXPLICIT DEFENSE-IN-DEPTH DENIES (always win over broader rules)")
        lines.append(";; Never access any interactive user home directory (~/.aws, ~/.ssh, ~/.config, browsers, Keychains)")
        lines.append("(deny file-read* file-write* (subpath \"/Users\"))")
        lines.append("(deny file-read-metadata (subpath \"/Users\"))")
        lines.append(";; Never access mounted external/network volumes")
        lines.append("(deny file-read* file-write* (subpath \"/Volumes\"))")
        lines.append(";; Never modify applications or persistence mechanisms")
        lines.append("(deny file-write* (subpath \"/Applications\"))")
        lines.append("(deny file-write* (subpath \"/Library/LaunchDaemons\"))")
        lines.append("(deny file-write* (subpath \"/Library/LaunchAgents\"))")
        lines.append("(deny file-write* (subpath \"/System/Library/LaunchDaemons\"))")
        lines.append("(deny file-write* (subpath \"/System/Library/LaunchAgents\"))")
        lines.append("")

        return lines.joined(separator: "\n")
    }

    /// The ready file is written here, then renamed into place.
    static func readyFileStagingPath(for readyFile: String) -> String { readyFile + ".tmp" }

    /// Extra rule for the exact `--ready-file` path plus its staging name. The ready file's directory
    /// is often shared, such as `/tmp`, so it is never opened up as a whole.
    static func readyFileRule(for readyFile: String) throws -> String {
        let paths = pathSpellings(readyFile)
        for path in paths { try validateSandboxPath(path, label: "readyFilePath", forbidUserHomes: true) }
        let parents = pathSpellings((readyFile as NSString).deletingLastPathComponent)
        func literals(_ paths: [String]) -> String { paths.map { "(literal \"\($0)\")" }.joined(separator: " ") }
        return """

        ;; Explicit --ready-file output target
        (allow file-read-metadata \(literals(parents)))
        (allow file-read* file-write* \(literals(paths + paths.map(readyFileStagingPath))))

        """
    }

    /// `path` with symlinks resolved, then as given when that differs.
    private static func pathSpellings(_ path: String) -> [String] {
        let canonical = SandboxedWorkspaceExecutor.posixCanonicalPath(path)
        return canonical == path ? [path] : [canonical, path]
    }

    private static func renderRemoteSocketRule(endpoint: String, label: String) throws -> String {
        guard EgressTunnelConfig.isValidEndpoint(endpoint),
              let lastColon = endpoint.lastIndex(of: ":") else {
            throw WorkerSandboxError.invalidEndpoint("Invalid endpoint '\(endpoint)' for \(label)")
        }
        var host = String(endpoint[..<lastColon])
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        let port = String(endpoint[endpoint.index(after: lastColon)...])

        // macOS Seatbelt `(remote tcp ...)` only accepts `localhost:<port>` or `*:<port>` —
        // arbitrary hostnames and IP literals fail compilation with exit 65
        // ("host must be * or localhost in network address").
        // Loopback endpoints are pinned in-kernel by Seatbelt to `localhost:<port>`.
        // Non-loopback endpoints are port-scoped in Seatbelt (`*:<port>`) and destination-pinned
        // at the kernel packet filter layer via `generateWorkerPFEgressRules(config:)` (`pf`
        // `user <serviceUser>` anchor installed by `generateDaemonBundle`).
        let normalizedHost = host.lowercased()
        let sbplTarget: String
        if normalizedHost == "localhost" || normalizedHost == "127.0.0.1" || normalizedHost == "::1" {
            sbplTarget = "localhost:\(port)"
        } else {
            sbplTarget = "*:\(port)"
        }
        return ";; \(label) (\(endpoint))\n(allow network-outbound (remote tcp \"\(sbplTarget)\"))"
    }

    /// Generates companion UID-scoped macOS `pf` egress rules that enforce exact destination
    /// host/IP + port pinning for `config.serviceUser` at the kernel packet-filter boundary
    /// (complementing Seatbelt's `localhost`/`*` port-level SBPL restriction).
    static func generateWorkerPFEgressRules(config: WorkerSandboxConfig = WorkerSandboxConfig()) throws -> String {
        try config.validate()

        func parseEndpoint(_ endpoint: String, label: String) throws -> (host: String, port: String) {
            guard EgressTunnelConfig.isValidEndpoint(endpoint),
                  let lastColon = endpoint.lastIndex(of: ":") else {
                throw WorkerSandboxError.invalidEndpoint("Invalid endpoint '\(endpoint)' for \(label)")
            }
            var host = String(endpoint[..<lastColon])
            if host.hasPrefix("[") && host.hasSuffix("]") {
                host = String(host.dropFirst().dropLast())
            }
            let port = String(endpoint[endpoint.index(after: lastColon)...])
            return (host, port)
        }

        let relay = try parseEndpoint(config.egressRelayEndpoint, label: "Ditto Egress Relay")
        let control = try parseEndpoint(config.controlPlaneEndpoint, label: "Ditto Control Plane HTTPS")
        let user = config.serviceUser

        var rules: [String] = [
            "# mac-runner Companion UID-Scoped pf Egress Pinning Anchor",
            "# Enforces exact destination host/IP + port pinning for \(user) outside Seatbelt.",
            "# Ditto Egress Relay (\(config.egressRelayEndpoint))",
            "pass out quick proto tcp from any to \(relay.host) port \(relay.port) user \(user)",
            "# Ditto Control Plane HTTPS (\(config.controlPlaneEndpoint))",
            "pass out quick proto tcp from any to \(control.host) port \(control.port) user \(user)"
        ]
        if config.allowLoopbackIPC {
            rules.append("# Optional loopback IPC")
            rules.append("pass out quick proto tcp from any to { 127.0.0.1, ::1 } user \(user)")
        }
        rules.append("# Fail-closed drop for all other outbound TCP/UDP from \(user)")
        rules.append("block drop out quick proto { tcp udp } user \(user)")
        return rules.joined(separator: "\n") + "\n"
    }

    // MARK: - LaunchDaemon Plist & `_dittocompute` Provisioning Bundle

    /// Generates the complete unprivileged `_dittocompute` LaunchDaemon bundle:
    /// Seatbelt `.sb` profile, `/Library/LaunchDaemons/com.ditto.compute.worker.plist`,
    /// and a repeatable administrator setup script creating `_dittocompute` with no interactive shell/home.
    static func generateDaemonBundle(
        config: WorkerSandboxConfig = WorkerSandboxConfig(),
        daemonLabel: String = WorkerSandboxConfig.defaultDaemonLabel,
        seatbeltProfilePath: String = WorkerSandboxConfig.defaultProfilePath
    ) throws -> WorkerDaemonBundle {
        try config.validate()
        try validateSandboxPath(seatbeltProfilePath, label: "seatbeltProfilePath", forbidUserHomes: true)
        guard daemonLabel.range(of: #"^[A-Za-z0-9._-]{3,128}$"#, options: .regularExpression) != nil else {
            throw WorkerSandboxError.invalidPath("Invalid LaunchDaemon label '\(daemonLabel)'")
        }

        let profile = try generateSeatbeltProfile(config: config)
        let pfRules = try generateWorkerPFEgressRules(config: config)
        let binaryPath = config.workerBinaryPath ?? WorkerSandboxConfig.defaultBinaryPath
        let launchDaemonPlistPath = "/Library/LaunchDaemons/\(daemonLabel).plist"
        let pfEgressAnchorPath = "/etc/pf.anchors/\(daemonLabel)"
        let logDir = "/var/log/ditto-compute"

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(xmlEscape(daemonLabel))</string>
            <key>UserName</key>
            <string>\(xmlEscape(config.serviceUser))</string>
            <key>GroupName</key>
            <string>daemon</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(sandboxExecPath)</string>
                <string>-f</string>
                <string>\(xmlEscape(seatbeltProfilePath))</string>
                <string>\(xmlEscape(binaryPath))</string>
                <string>sidecar</string>
                <string>--mode</string>
                <string>idle-only</string>
            </array>
            <key>EnvironmentVariables</key>
            <dict>
                <key>DITTO_COMPUTE_SANDBOXED</key>
                <string>1</string>
                <key>DITTO_LEASE_DATA_ROOT</key>
                <string>\(xmlEscape(config.leaseDataRoot))</string>
                <key>DITTO_EGRESS_RELAY</key>
                <string>\(xmlEscape(config.egressRelayEndpoint))</string>
                <key>HOME</key>
                <string>\(xmlEscape(config.leaseDataRoot))</string>
                <key>TMPDIR</key>
                <string>\(xmlEscape(config.leaseDataRoot))/tmp</string>
            </dict>
            <key>WorkingDirectory</key>
            <string>\(xmlEscape(config.leaseDataRoot))</string>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>
            <key>Umask</key>
            <integer>63</integer>
            <key>ProcessType</key>
            <string>Background</string>
            <key>LowPriorityIO</key>
            <true/>
            <key>StandardOutPath</key>
            <string>\(logDir)/worker.stdout.log</string>
            <key>StandardErrorPath</key>
            <string>\(logDir)/worker.stderr.log</string>
        </dict>
        </plist>
        """

        let setupScript = """
        #!/bin/zsh
        set -euo pipefail

        # Provision unprivileged Ditto Compute service account (\(config.serviceUser)) + Seatbelt LaunchDaemon
        if [[ "$(id -u)" -ne 0 ]]; then
          echo "Error: run this provisioning script as root (sudo)." >&2
          exit 1
        fi

        SERVICE_USER='\(config.serviceUser)'
        LEASE_ROOT='\(config.leaseDataRoot)'
        PROFILE_PATH='\(seatbeltProfilePath)'
        PLIST_PATH='\(launchDaemonPlistPath)'
        PF_ANCHOR_PATH='\(pfEgressAnchorPath)'
        PF_ANCHOR_NAME='\(daemonLabel)'
        LOG_DIR='\(logDir)'

        # 1. Create unprivileged system service user (UID 400-499, /usr/bin/false shell, no /Users home)
        if ! /usr/bin/dscl . -read "/Users/${SERVICE_USER}" >/dev/null 2>&1; then
          NEXT_UID=450
          while /usr/bin/dscl . -list /Users UniqueID | awk '{print $2}' | grep -qx "${NEXT_UID}"; do
            NEXT_UID=$((NEXT_UID + 1))
          done
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}"
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" UniqueID "${NEXT_UID}"
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" PrimaryGroupID 1
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" UserShell /usr/bin/false
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" NFSHomeDirectory /var/empty
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" RealName "Ditto Compute Worker"
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" IsHidden 1
          /usr/bin/dscl . -create "/Users/${SERVICE_USER}" Password '*'
        fi

        # 2. Provision dedicated lease data root (0700 owned by service user, outside /Users)
        #    Never recurse: on re-runs these are writable by the service user, and a recursive chown
        #    would re-own any root file hard-linked into them. Root only touches entries of root-owned
        #    parents; anything inside the lease root is created by the service user itself.
        /bin/mkdir -p "${LEASE_ROOT}" "${LEASE_ROOT}-attestation" "${LOG_DIR}" "$(dirname "${PROFILE_PATH}")"
        /usr/sbin/chown -h "${SERVICE_USER}:daemon" "${LEASE_ROOT}" "${LEASE_ROOT}-attestation" "${LOG_DIR}"
        /bin/chmod -h 0700 "${LEASE_ROOT}" "${LEASE_ROOT}-attestation"
        /bin/chmod -h 0750 "${LOG_DIR}"
        /usr/bin/sudo -n -u "${SERVICE_USER}" /bin/mkdir -p "${LEASE_ROOT}/tmp"
        /usr/bin/sudo -n -u "${SERVICE_USER}" /bin/chmod -h 0700 "${LEASE_ROOT}/tmp"

        # 3. Install read-only Seatbelt profile, LaunchDaemon plist, and companion pf egress anchor
        /usr/sbin/chown root:wheel "${PROFILE_PATH}" "${PLIST_PATH}"
        /bin/chmod 0644 "${PROFILE_PATH}" "${PLIST_PATH}"
        /bin/cat <<'DITTO_PF_EOF' > "${PF_ANCHOR_PATH}"
        \(pfRules.trimmingCharacters(in: .newlines))
        DITTO_PF_EOF
        /usr/sbin/chown root:wheel "${PF_ANCHOR_PATH}"
        /bin/chmod 0644 "${PF_ANCHOR_PATH}"
        /sbin/pfctl -a "${PF_ANCHOR_NAME}" -f "${PF_ANCHOR_PATH}"
        if ! /usr/bin/grep -qF "anchor \"${PF_ANCHOR_NAME}\"" /etc/pf.conf; then
          /usr/bin/printf '\n# Ditto Compute worker UID-scoped egress pinning\nanchor "%s"\nload anchor "%s" from "%s"\n' "${PF_ANCHOR_NAME}" "${PF_ANCHOR_NAME}" "${PF_ANCHOR_PATH}" >> /etc/pf.conf
        fi
        /sbin/pfctl -f /etc/pf.conf
        /sbin/pfctl -E 2>/dev/null || true

        # 4. Load daemon under launchd
        /bin/launchctl bootout system "${PLIST_PATH}" 2>/dev/null || true
        /bin/launchctl bootstrap system "${PLIST_PATH}"
        echo "Installed and started ${SERVICE_USER} sandboxed worker daemon (${PLIST_PATH})."
        """

        return WorkerDaemonBundle(
            serviceUser: config.serviceUser,
            daemonLabel: daemonLabel,
            leaseDataRoot: config.leaseDataRoot,
            seatbeltProfilePath: seatbeltProfilePath,
            launchDaemonPlistPath: launchDaemonPlistPath,
            pfEgressAnchorPath: pfEgressAnchorPath,
            seatbeltProfile: profile,
            launchDaemonPlist: plist,
            pfEgressRules: pfRules,
            setupScript: setupScript
        )
    }

    // MARK: - Sandboxed Child Execution

    /// Executes a command strictly inside `/usr/bin/sandbox-exec -f <profile>` with a scrubbed
    /// environment and a clean working directory (default `/`, matching `launchd` daemons so
    /// `/Users/...` is never inherited as CWD).
    ///
    /// Uses `posix_spawn` + explicit `waitpid` ownership (rather than `Foundation.Process`) so
    /// the child PID cannot be auto-reaped and recycled before timeout escalation (`SIGTERM` ->
    /// `SIGKILL`), and streams stdout/stderr incrementally so callers are informed if a descendant
    /// keeps the pipe open past child exit.
    static func runSandboxed(
        profileContent: String,
        executablePath: String,
        arguments: [String] = [],
        workingDirectory: String = "/",
        timeoutSeconds: TimeInterval = 10.0,
        eofWaitSeconds: TimeInterval = 2.0
    ) throws -> (exitCode: Int32, output: String) {
        guard FileManager.default.isExecutableFile(atPath: sandboxExecPath) else {
            throw WorkerSandboxError.sandboxExecUnavailable
        }
        guard executablePath.hasPrefix("/") else {
            throw WorkerSandboxError.invalidPath("Executable path must be absolute")
        }

        let tempProfileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ditto-worker-\(UUID().uuidString).sb")
        do {
            try profileContent.write(to: tempProfileURL, atomically: true, encoding: .utf8)
            _ = Darwin.chmod(tempProfileURL.path, 0o600)
        } catch {
            throw WorkerSandboxError.profileWriteFailed(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: tempProfileURL) }

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            return (-1, "pipe() failed: errno \(errno)")
        }
        _ = Darwin.fcntl(pipeFDs[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            Darwin.close(readFD)
            Darwin.close(writeFD)
            return (-1, "posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        guard posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory) == 0 else {
            Darwin.close(readFD)
            Darwin.close(writeFD)
            return (-1, "posix_spawn_file_actions setup failed")
        }

        var spawnAttr: posix_spawnattr_t?
        guard posix_spawnattr_init(&spawnAttr) == 0 else {
            Darwin.close(readFD)
            Darwin.close(writeFD)
            return (-1, "posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&spawnAttr) }

        // Close all inherited FDs not referenced by fileActions and place the sandboxed child
        // in its own process group (pgid == pid) so timeout kills clean up descendants safely.
        let spawnFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        guard posix_spawnattr_setflags(&spawnAttr, spawnFlags) == 0,
              posix_spawnattr_setpgroup(&spawnAttr, 0) == 0 else {
            Darwin.close(readFD)
            Darwin.close(writeFD)
            return (-1, "posix_spawnattr configuration failed")
        }

        let argvStrings = [sandboxExecPath, "-f", tempProfileURL.path, executablePath] + arguments
        let envStrings = ["PATH=/usr/bin:/bin", "LC_ALL=C"]

        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var childPID: pid_t = 0
        let spawnRC = posix_spawn(&childPID, sandboxExecPath, &fileActions, &spawnAttr, &cArgv, &cEnvp)
        // Parent never writes to the pipe; close writeFD immediately so EOF arrives when child exits.
        Darwin.close(writeFD)

        guard spawnRC == 0, childPID > 0 else {
            Darwin.close(readFD)
            return (-1, "posix_spawn failed: errno \(spawnRC)")
        }

        final class PipeReaderState: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private var cancelRequested = false
            private var reachedEOF = false

            func append(_ chunk: UnsafeRawBufferPointer) {
                lock.lock()
                if let base = chunk.baseAddress, chunk.count > 0 {
                    data.append(base.assumingMemoryBound(to: UInt8.self), count: chunk.count)
                }
                lock.unlock()
            }

            func requestCancel() {
                lock.lock()
                cancelRequested = true
                lock.unlock()
            }

            var isCancelled: Bool {
                lock.lock()
                defer { lock.unlock() }
                return cancelRequested
            }

            func markEOF() {
                lock.lock()
                reachedEOF = true
                lock.unlock()
            }

            func snapshot() -> (data: Data, reachedEOF: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (data, reachedEOF)
            }
        }

        let readerState = PipeReaderState()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                Darwin.close(readFD)
                readGroup.leave()
            }
            var buf = [UInt8](repeating: 0, count: 16_384)
            while !readerState.isCancelled {
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 50)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    continue
                }
                if (pfd.revents & Int16(POLLIN | POLLHUP)) != 0 {
                    let n = Darwin.read(readFD, &buf, buf.count)
                    if n > 0 {
                        buf.withUnsafeBytes { raw in
                            readerState.append(UnsafeRawBufferPointer(rebasing: raw[0..<n]))
                        }
                    } else if n == 0 {
                        readerState.markEOF()
                        break
                    } else if errno != EINTR {
                        break
                    }
                } else if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                    break
                }
            }
        }

        enum WaitState {
            case running
            case exited
            case failed(Int32)
        }

        var status: Int32 = 0
        var waitState: WaitState = .running

        func pollChildExit() -> WaitState {
            while true {
                let w = Darwin.waitpid(childPID, &status, WNOHANG)
                if w == childPID {
                    waitState = .exited
                    return .exited
                }
                if w < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    waitState = .failed(err)
                    return .failed(err)
                }
                return .running
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while case .running = pollChildExit(), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }

        if case .failed(let waitErrno) = waitState {
            readerState.requestCancel()
            _ = readGroup.wait(timeout: .now() + 0.5)
            return (-1, "sandbox-exec waitpid failed: errno \(waitErrno)")
        }

        if case .running = waitState {
            // Child PID/PGID is exclusively owned and unreaped, so signaling cannot hit a reused PID.
            _ = Darwin.kill(-childPID, SIGTERM)
            _ = Darwin.kill(childPID, SIGTERM)
            let killDeadline = ProcessInfo.processInfo.systemUptime + 1.0
            while case .running = pollChildExit(), ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if case .running = waitState {
                _ = Darwin.kill(-childPID, SIGKILL)
                _ = Darwin.kill(childPID, SIGKILL)
                while case .running = waitState {
                    let w = Darwin.waitpid(childPID, &status, 0)
                    if w == childPID {
                        waitState = .exited
                    } else if w < 0 {
                        let err = errno
                        if err == EINTR { continue }
                        waitState = .failed(err)
                    }
                }
            }
            readerState.requestCancel()
            _ = readGroup.wait(timeout: .now() + 0.5)
            return (-1, "sandbox-exec timed out after \(timeoutSeconds)s")
        }

        let waitResult = readGroup.wait(timeout: .now() + eofWaitSeconds)
        if waitResult == .timedOut {
            // Direct child exited, but a descendant in its process group still holds stdout/stderr open.
            // Terminate the spawned process group before cancelling the pipe reader.
            _ = Darwin.kill(-childPID, SIGKILL)
            readerState.requestCancel()
            _ = readGroup.wait(timeout: .now() + 0.5)
            let partial = String(data: readerState.snapshot().data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = partial.isEmpty
                ? "sandbox-exec output incomplete: pipe did not reach EOF after child exit"
                : "sandbox-exec output incomplete: pipe did not reach EOF after child exit; partial output: \(partial)"
            return (-1, detail)
        }

        let snapshot = readerState.snapshot()
        let output = String(data: snapshot.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !snapshot.reachedEOF {
            return (-1, "sandbox-exec output incomplete: pipe read ended before EOF")
        }

        let exitCode: Int32
        if (status & 0x7f) == 0 {
            exitCode = (status >> 8) & 0xff
        } else {
            exitCode = 128 + (status & 0x7f)
        }
        return (exitCode, output)
    }

    // MARK: - Live Runtime Containment Detection

    /// Queries macOS `sandbox_check(getpid(), NULL, 0)` dynamically via `dlsym` to determine
    /// whether the current process is confined inside a Seatbelt sandbox.
    static func isCurrentProcessSandboxed() -> Bool {
        if let handle = dlopen(nil, RTLD_NOW),
           let sym = dlsym(handle, "sandbox_check") {
            let fn = unsafeBitCast(sym, to: SandboxCheckFn.self)
            // SANDBOX_FILTER_NONE == 0; returns 1 when sandboxed, 0 when unsandboxed.
            return fn(getpid(), nil, 0) == 1
        }
        return false
    }

    /// Evaluates whether the worker runs under an unprivileged non-root account
    /// (separate from the interactive console user, dedicated `_`-prefixed service user, or sandbox-confined).
    static func isUnprivilegedWorkerUser(
        euid: uid_t = geteuid(),
        username: String? = nil,
        consoleUserUID: uid_t? = nil,
        seatbeltActive: Bool? = nil
    ) -> Bool {
        // Root (UID 0) is NEVER an unprivileged worker user.
        guard euid != 0 else { return false }

        let resolvedUsername: String?
        if let username {
            resolvedUsername = username
        } else if let pw = getpwuid(euid), let namePtr = pw.pointee.pw_name {
            resolvedUsername = String(cString: namePtr)
        } else {
            resolvedUsername = nil
        }

        // Dedicated service accounts (_dittocompute, _macrunner, etc.) are unprivileged & separate.
        if let name = resolvedUsername, name.hasPrefix("_") {
            return true
        }

        // Check whether current EUID differs from interactive GUI console user (/dev/console owner).
        let effectiveConsoleUID: uid_t?
        if let consoleUserUID {
            effectiveConsoleUID = consoleUserUID
        } else {
            var st = stat()
            if stat("/dev/console", &st) == 0 && st.st_uid != 0 {
                effectiveConsoleUID = st.st_uid
            } else {
                effectiveConsoleUID = nil
            }
        }
        if let consoleUID = effectiveConsoleUID, euid != consoleUID {
            return true
        }

        // Non-root process strictly confined by Seatbelt sandbox also satisfies containment.
        let isSandboxed = seatbeltActive ?? isCurrentProcessSandboxed()
        return isSandboxed
    }

    private static func xmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
