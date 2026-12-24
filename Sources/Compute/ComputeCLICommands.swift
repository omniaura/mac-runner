import Foundation

/// Parsed `mac-runner vm <subcommand>` arguments.
enum VMCommand: Equatable {
    case list(json: Bool)
    case create(CreateOptions)
    case start(target: String, json: Bool)
    case stop(target: String, force: Bool, json: Bool)
    case destroy(target: String, force: Bool)
    case status(target: String?, json: Bool)

    struct CreateOptions: Equatable {
        var name: String
        var baseImagePath: String
        var auxiliaryStoragePath: String?
        var hardwareModelPath: String?
        var vcpus: Int = MacOSVMConstants.defaultVCPUs
        var memoryGB: Int = Int(MacOSVMConstants.defaultMemoryBytes / 1_073_741_824)
        var diskGB: Int = Int(MacOSVMConstants.defaultDiskBytes / 1_073_741_824)
        var networkMode: VMNetworkMode? = nil
        var egressInterface: String?
        var egressEndpoint: String?
        var enableGPU: Bool = true
        var guestMacOSMajorVersion: Int = MacOSVMConstants.minimumGuestMacOSMajorVersion
        var json: Bool = false
    }

    static let usage = """
    Usage:
      mac-runner vm list [--json]
      mac-runner vm create <name> --image <path> [--hardware-model <path>] [--aux-storage <path>]
                           [--vcpus N] [--memory-gb N] [--disk-gb N] [--guest-macos N]
                           [--network isolated|egress-tunnel|none] [--egress-interface <if>]
                           [--egress-endpoint <host:port>] [--no-gpu] [--json]
                           (Note: --hardware-model and --aux-storage are required to start with Virtualization.framework)
      mac-runner vm start <name|id> [--json]
      mac-runner vm stop <name|id> [--force] [--json]
      mac-runner vm destroy <name|id> [--graceful]
      mac-runner vm status [<name|id>] [--json]
    """

    static func parse(_ args: [String]) -> Result<VMCommand, CLIParseError> {
        guard let sub = args.first else {
            return .failure(.message("vm subcommand required (list|create|start|stop|destroy|status)"))
        }
        let rest = Array(args.dropFirst())

        switch sub {
        case "list":
            var json = false
            for arg in rest {
                if arg == "--json" { json = true }
                else { return .failure(.message("Unknown option '\(arg)'")) }
            }
            return .success(.list(json: json))

        case "create":
            return parseCreate(rest)

        case "start":
            var target: String?
            var json = false
            for arg in rest {
                if arg == "--json" { json = true }
                else if !arg.hasPrefix("-"), target == nil { target = arg }
                else { return .failure(.message("Unknown option '\(arg)'")) }
            }
            guard let target else { return .failure(.message("VM name or ID required")) }
            return .success(.start(target: target, json: json))

        case "stop":
            var target: String?
            var force = false
            var json = false
            for arg in rest {
                switch arg {
                case "--force", "-f": force = true
                case "--json": json = true
                default:
                    if !arg.hasPrefix("-"), target == nil { target = arg }
                    else { return .failure(.message("Unknown option '\(arg)'")) }
                }
            }
            guard let target else { return .failure(.message("VM name or ID required")) }
            return .success(.stop(target: target, force: force, json: json))

        case "destroy":
            var target: String?
            var force = true
            for arg in rest {
                switch arg {
                case "--force", "-f": force = true
                case "--graceful": force = false
                default:
                    if !arg.hasPrefix("-"), target == nil { target = arg }
                    else { return .failure(.message("Unknown option '\(arg)'")) }
                }
            }
            guard let target else { return .failure(.message("VM name or ID required")) }
            return .success(.destroy(target: target, force: force))

        case "status":
            var target: String?
            var json = false
            for arg in rest {
                if arg == "--json" { json = true }
                else if !arg.hasPrefix("-"), target == nil { target = arg }
                else { return .failure(.message("Unknown option '\(arg)'")) }
            }
            return .success(.status(target: target, json: json))

        default:
            return .failure(.message("Unknown vm subcommand '\(sub)'"))
        }
    }

    private static func parseCreate(_ args: [String]) -> Result<VMCommand, CLIParseError> {
        var name: String?
        var imagePath: String?
        var opts = CreateOptions(name: "", baseImagePath: "")

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--image", "--base-image":
                guard i + 1 < args.count else { return .failure(.message("\(arg) requires a path")) }
                imagePath = args[i + 1]
                i += 2
            case "--aux-storage":
                guard i + 1 < args.count else { return .failure(.message("\(arg) requires a path")) }
                opts.auxiliaryStoragePath = args[i + 1]
                i += 2
            case "--hardware-model":
                guard i + 1 < args.count else { return .failure(.message("\(arg) requires a path")) }
                opts.hardwareModelPath = args[i + 1]
                i += 2
            case "--vcpus":
                guard i + 1 < args.count, let v = Int(args[i + 1]), v > 0 else {
                    return .failure(.message("--vcpus requires a positive integer"))
                }
                opts.vcpus = v
                i += 2
            case "--memory-gb":
                let minGB = Int(MacOSVMConstants.minimumMemoryBytes / 1_073_741_824)
                let maxGB = Int(MacOSVMConstants.maximumMemoryBytes / 1_073_741_824)
                guard i + 1 < args.count, let v = Int(args[i + 1]), (minGB...maxGB).contains(v) else {
                    return .failure(.message("--memory-gb must be an integer between \(minGB) and \(maxGB)"))
                }
                opts.memoryGB = v
                i += 2
            case "--disk-gb":
                let minGB = Int(MacOSVMConstants.minimumDiskBytes / 1_073_741_824)
                let maxGB = Int(MacOSVMConstants.maximumDiskBytes / 1_073_741_824)
                guard i + 1 < args.count, let v = Int(args[i + 1]), (minGB...maxGB).contains(v) else {
                    return .failure(.message("--disk-gb must be an integer between \(minGB) and \(maxGB)"))
                }
                opts.diskGB = v
                i += 2
            case "--network":
                guard i + 1 < args.count, let mode = VMNetworkMode(rawValue: args[i + 1].lowercased()) else {
                    return .failure(.message("--network must be one of: isolated, egress-tunnel, none"))
                }
                opts.networkMode = mode
                i += 2
            case "--egress-interface":
                guard i + 1 < args.count else { return .failure(.message("--egress-interface requires a value")) }
                opts.egressInterface = args[i + 1]
                i += 2
            case "--egress-endpoint":
                guard i + 1 < args.count else { return .failure(.message("--egress-endpoint requires host:port")) }
                opts.egressEndpoint = args[i + 1]
                i += 2
            case "--no-gpu":
                opts.enableGPU = false
                i += 1
            case "--guest-macos":
                guard i + 1 < args.count, let v = Int(args[i + 1]) else {
                    return .failure(.message("--guest-macos requires a major version number (e.g. 14)"))
                }
                opts.guestMacOSMajorVersion = v
                i += 2
            case "--json":
                opts.json = true
                i += 1
            default:
                if !arg.hasPrefix("-"), name == nil {
                    name = arg
                    i += 1
                } else {
                    return .failure(.message("Unknown option '\(arg)'"))
                }
            }
        }

        guard let name else { return .failure(.message("VM name required")) }
        guard let imagePath else { return .failure(.message("--image <path> is required")) }
        if opts.egressEndpoint != nil && opts.egressInterface == nil {
            return .failure(.message("--egress-endpoint requires --egress-interface"))
        }
        if opts.egressInterface != nil {
            if let mode = opts.networkMode, mode != .egressTunnel {
                return .failure(.message("--egress-interface and --egress-endpoint require --network egress-tunnel"))
            }
            opts.networkMode = .egressTunnel
        }
        opts.name = name
        opts.baseImagePath = imagePath
        return .success(.create(opts))
    }
}

/// Parsed `mac-runner attest` arguments.
struct AttestCommand: Equatable {
    var challengeNonce: String?
    var json: Bool = false
    var includeBenchmark: Bool = false
    var operatingMode: NodeOperatingMode = .dedicated
    var targetTier: SecurityTier?
    var expectedTeamID: String?

    static let usage = """
    Usage: mac-runner attest [--challenge <nonce>] [--with-benchmark] [--mode dedicated|idle-only]
                             [--tier 1|2|2-mdm] [--expected-team-id <team-id>] [--json]
    """

    static func parse(_ args: [String]) -> Result<AttestCommand, CLIParseError> {
        var cmd = AttestCommand()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--challenge", "--nonce":
                guard i + 1 < args.count else { return .failure(.message("\(args[i]) requires a nonce")) }
                cmd.challengeNonce = args[i + 1]
                i += 2
            case "--json":
                cmd.json = true
                i += 1
            case "--with-benchmark":
                cmd.includeBenchmark = true
                i += 1
            case "--mode":
                guard i + 1 < args.count, let mode = NodeOperatingMode(rawValue: args[i + 1].lowercased()) else {
                    return .failure(.message("--mode must be 'dedicated' or 'idle-only'"))
                }
                cmd.operatingMode = mode
                i += 2
            case "--tier":
                guard i + 1 < args.count, let tier = SecurityTier(cliValue: args[i + 1]) else {
                    return .failure(.message("--tier must be one of: 1, 2, 2-mdm (or tier1, tier2, tier2-mdm)"))
                }
                cmd.targetTier = tier
                i += 2
            case "--expected-team-id":
                guard i + 1 < args.count else { return .failure(.message("--expected-team-id requires a Team ID")) }
                cmd.expectedTeamID = args[i + 1]
                i += 2
            default:
                return .failure(.message("Unknown option '\(args[i])'"))
            }
        }
        return .success(cmd)
    }
}

/// Parsed `mac-runner security-check` arguments.
struct SecurityCheckCommand: Equatable {
    var targetTier: SecurityTier = .tier2Confidential
    var expectedTeamID: String?
    var mdmCertPath: String?
    var mdmRootCertPath: String?
    var json: Bool = false

    static let usage = """
    Usage: mac-runner security-check [--tier 1|2|2-mdm] [--expected-team-id <team-id>]
                                     [--mdm-cert <path>] [--mdm-root <path>] [--json]
    """

    static func parse(_ args: [String]) -> Result<SecurityCheckCommand, CLIParseError> {
        var cmd = SecurityCheckCommand()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--tier":
                guard i + 1 < args.count, let tier = SecurityTier(cliValue: args[i + 1]) else {
                    return .failure(.message("--tier must be one of: 1, 2, 2-mdm (or tier1, tier2, tier2-mdm)"))
                }
                cmd.targetTier = tier
                i += 2
            case "--expected-team-id":
                guard i + 1 < args.count else { return .failure(.message("--expected-team-id requires a Team ID")) }
                cmd.expectedTeamID = args[i + 1]
                i += 2
            case "--mdm-cert":
                guard i + 1 < args.count else { return .failure(.message("--mdm-cert requires a file path")) }
                cmd.mdmCertPath = args[i + 1]
                i += 2
            case "--mdm-root":
                guard i + 1 < args.count else { return .failure(.message("--mdm-root requires a file path")) }
                cmd.mdmRootCertPath = args[i + 1]
                i += 2
            case "--json":
                cmd.json = true
                i += 1
            default:
                return .failure(.message("Unknown option '\(args[i])'"))
            }
        }
        return .success(cmd)
    }
}

/// JSON report emitted by `mac-runner security-check --json`.
struct SecurityCheckReport: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var requestedTier: SecurityTier
    var satisfied: Bool
    var highestEligibleTier: SecurityTier
    var blockingReasons: [String]
    var userspaceNetworkIsolated: Bool
    var egressRelayEnforced: Bool
    var egressPolicy: EgressPolicy
    var unprivilegedWorkerUser: Bool
    var seatbeltSandboxActive: Bool
    var publicPoolIsolationReady: Bool
    var publicPoolBlockingReasons: [String]
    var posture: HostSecurityPosture

    static let currentSchemaVersion = 2

    init(
        schemaVersion: Int = SecurityCheckReport.currentSchemaVersion,
        requestedTier: SecurityTier,
        satisfied: Bool,
        highestEligibleTier: SecurityTier,
        blockingReasons: [String],
        posture: HostSecurityPosture
    ) {
        self.schemaVersion = schemaVersion
        self.requestedTier = requestedTier
        self.satisfied = satisfied
        self.highestEligibleTier = highestEligibleTier
        self.blockingReasons = blockingReasons
        self.userspaceNetworkIsolated = posture.userspaceNetworkIsolated
        self.egressRelayEnforced = posture.egressRelayEnforced
        self.egressPolicy = posture.egressPolicy
        self.unprivilegedWorkerUser = posture.unprivilegedWorkerUser
        self.seatbeltSandboxActive = posture.seatbeltSandboxActive
        self.publicPoolIsolationReady = posture.publicPoolIsolationReady
        self.publicPoolBlockingReasons = posture.publicPoolBlockingReasons
        self.posture = posture
    }
}

/// Parsed `mac-runner sandbox-profile` arguments.
struct SandboxProfileCommand: Equatable {
    var leaseDataRoot: String = WorkerSandboxConfig.defaultLeaseDataRoot
    var serviceUser: String = WorkerSandboxConfig.defaultServiceUser
    var egressRelayEndpoint: String = WorkerSandboxConfig.defaultEgressRelayEndpoint
    var controlPlaneEndpoint: String = WorkerSandboxConfig.defaultControlPlaneEndpoint
    var workerBinaryPath: String = WorkerSandboxConfig.defaultBinaryPath
    var allowLoopbackIPC: Bool = false
    var outputPath: String?

    static let usage = """
    Usage: mac-runner sandbox-profile [--lease-root <path>] [--user <name>]
                                      [--egress-relay <host:port>] [--control-plane <host:port>]
                                      [--binary <path>] [--allow-loopback-ipc] [--output <path>]
    """

    static func parse(_ args: [String]) -> Result<SandboxProfileCommand, CLIParseError> {
        var cmd = SandboxProfileCommand()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--lease-root":
                guard i + 1 < args.count else { return .failure(.message("--lease-root requires a path")) }
                cmd.leaseDataRoot = args[i + 1]
                i += 2
            case "--user":
                guard i + 1 < args.count else { return .failure(.message("--user requires a service username")) }
                cmd.serviceUser = args[i + 1]
                i += 2
            case "--egress-relay", "--relay":
                guard i + 1 < args.count else { return .failure(.message("\(args[i]) requires host:port")) }
                cmd.egressRelayEndpoint = args[i + 1]
                i += 2
            case "--control-plane":
                guard i + 1 < args.count else { return .failure(.message("--control-plane requires host:port")) }
                cmd.controlPlaneEndpoint = args[i + 1]
                i += 2
            case "--binary":
                guard i + 1 < args.count else { return .failure(.message("--binary requires an executable path")) }
                cmd.workerBinaryPath = args[i + 1]
                i += 2
            case "--allow-loopback-ipc":
                cmd.allowLoopbackIPC = true
                i += 1
            case "--output", "-o":
                guard i + 1 < args.count else { return .failure(.message("\(args[i]) requires a file path")) }
                cmd.outputPath = args[i + 1]
                i += 2
            default:
                return .failure(.message("Unknown option '\(args[i])'"))
            }
        }
        return .success(cmd)
    }

    func toSandboxConfig() -> WorkerSandboxConfig {
        WorkerSandboxConfig(
            leaseDataRoot: leaseDataRoot,
            serviceUser: serviceUser,
            egressRelayEndpoint: egressRelayEndpoint,
            controlPlaneEndpoint: controlPlaneEndpoint,
            workerBinaryPath: workerBinaryPath,
            allowLoopbackIPC: allowLoopbackIPC
        )
    }
}

/// Parsed `mac-runner install-daemon` arguments.
struct InstallDaemonCommand: Equatable {
    var serviceUser: String = WorkerSandboxConfig.defaultServiceUser
    var leaseDataRoot: String = WorkerSandboxConfig.defaultLeaseDataRoot
    var egressRelayEndpoint: String = WorkerSandboxConfig.defaultEgressRelayEndpoint
    var controlPlaneEndpoint: String = WorkerSandboxConfig.defaultControlPlaneEndpoint
    var workerBinaryPath: String = WorkerSandboxConfig.defaultBinaryPath
    var daemonLabel: String = WorkerSandboxConfig.defaultDaemonLabel
    var sandbox: Bool = true
    var outputDir: String?
    var json: Bool = false

    static let usage = """
    Usage: mac-runner install-daemon [--user _dittocompute] [--lease-root <path>]
                                     [--egress-relay <host:port>] [--control-plane <host:port>]
                                     [--binary <path>] [--label <launchd-label>] [--sandbox]
                                     [--output-dir <dir>] [--json]
    """

    static func parse(_ args: [String]) -> Result<InstallDaemonCommand, CLIParseError> {
        var cmd = InstallDaemonCommand()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--user":
                guard i + 1 < args.count else { return .failure(.message("--user requires a service username")) }
                cmd.serviceUser = args[i + 1]
                i += 2
            case "--lease-root":
                guard i + 1 < args.count else { return .failure(.message("--lease-root requires a path")) }
                cmd.leaseDataRoot = args[i + 1]
                i += 2
            case "--egress-relay", "--relay":
                guard i + 1 < args.count else { return .failure(.message("\(args[i]) requires host:port")) }
                cmd.egressRelayEndpoint = args[i + 1]
                i += 2
            case "--control-plane":
                guard i + 1 < args.count else { return .failure(.message("--control-plane requires host:port")) }
                cmd.controlPlaneEndpoint = args[i + 1]
                i += 2
            case "--binary":
                guard i + 1 < args.count else { return .failure(.message("--binary requires an executable path")) }
                cmd.workerBinaryPath = args[i + 1]
                i += 2
            case "--label":
                guard i + 1 < args.count else { return .failure(.message("--label requires a LaunchDaemon label")) }
                cmd.daemonLabel = args[i + 1]
                i += 2
            case "--sandbox":
                cmd.sandbox = true
                i += 1
            case "--output-dir", "-o":
                guard i + 1 < args.count else { return .failure(.message("\(args[i]) requires a directory path")) }
                cmd.outputDir = args[i + 1]
                i += 2
            case "--json":
                cmd.json = true
                i += 1
            default:
                return .failure(.message("Unknown option '\(args[i])'"))
            }
        }
        return .success(cmd)
    }

    func toSandboxConfig() -> WorkerSandboxConfig {
        WorkerSandboxConfig(
            leaseDataRoot: leaseDataRoot,
            serviceUser: serviceUser,
            egressRelayEndpoint: egressRelayEndpoint,
            controlPlaneEndpoint: controlPlaneEndpoint,
            workerBinaryPath: workerBinaryPath,
            allowLoopbackIPC: true
        )
    }
}

/// Parsed `mac-runner probe` arguments.
struct ProbeCommand: Equatable {
    var json: Bool = false
    var challengeNonce: String?
    var skipBenchmark: Bool = false
    var operatingMode: NodeOperatingMode = .dedicated

    static let usage = """
    Usage: mac-runner probe [--json] [--challenge <nonce>] [--skip-benchmark] [--mode dedicated|idle-only]
    """

    static func parse(_ args: [String]) -> Result<ProbeCommand, CLIParseError> {
        var cmd = ProbeCommand()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--json":
                cmd.json = true
                i += 1
            case "--challenge", "--nonce":
                guard i + 1 < args.count else { return .failure(.message("\(args[i]) requires a nonce")) }
                cmd.challengeNonce = args[i + 1]
                i += 2
            case "--skip-benchmark":
                cmd.skipBenchmark = true
                i += 1
            case "--mode":
                guard i + 1 < args.count, let mode = NodeOperatingMode(rawValue: args[i + 1].lowercased()) else {
                    return .failure(.message("--mode must be 'dedicated' or 'idle-only'"))
                }
                cmd.operatingMode = mode
                i += 2
            default:
                return .failure(.message("Unknown option '\(args[i])'"))
            }
        }
        return .success(cmd)
    }
}

/// Parsed `mac-runner sidecar` arguments + environment configuration.
struct SidecarCommand: Equatable {
    var port: UInt16 = 0
    var token: String = ""
    var exitOnStdinEOF: Bool = false
    var parentPID: pid_t?
    var operatingMode: NodeOperatingMode = .idleOnly
    var expectedTeamID: String?
    var sandbox: Bool = false
    var sandboxProfilePath: String?
    var leaseDataRoot: String = WorkerSandboxConfig.defaultLeaseDataRoot

    static let usage = """
    Usage: SIDECAR_TOKEN=<secret> mac-runner sidecar [--port <0-65535>] [--mode dedicated|idle-only]
                                                     [--expected-team-id <team-id>]
                                                     [--sandbox] [--sandbox-profile <path>] [--lease-root <path>]

    Environment:
      SIDECAR_TOKEN              (required) Shared bearer token — env var ONLY, never CLI flags
      SIDECAR_PORT               Optional loopback port on 127.0.0.1 (default: 0 for ephemeral)
      SIDECAR_EXIT_ON_STDIN_EOF  Set to 1 to exit cleanly when stdin closes (orphan protection)
      SIDECAR_PARENT_PID         Optional parent PID to monitor for clean shutdown on parent exit
    """

    static func parse(
        _ args: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<SidecarCommand, CLIParseError> {
        var cmd = SidecarCommand()

        // Parse environment defaults first (CLI --port can override SIDECAR_PORT).
        if let rawPort = environment["SIDECAR_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPort.isEmpty {
            guard let parsed = UInt16(rawPort) else {
                return .failure(.message("SIDECAR_PORT must be an integer between 0 and 65535"))
            }
            cmd.port = parsed
        }

        if let rawEOF = environment["SIDECAR_EXIT_ON_STDIN_EOF"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           rawEOF == "1" || rawEOF == "true" || rawEOF == "yes" {
            cmd.exitOnStdinEOF = true
        }

        if let rawParent = environment["SIDECAR_PARENT_PID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawParent.isEmpty {
            guard let parsed = Int32(rawParent), parsed > 1 else {
                return .failure(.message("SIDECAR_PARENT_PID must be a valid process ID > 1"))
            }
            cmd.parentPID = parsed
        }

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--token", "--auth-token", "--secret":
                return .failure(.message("SIDECAR_TOKEN must be passed via environment variable only, never as a CLI flag"))
            case "--host", "--bind":
                guard i + 1 < args.count else {
                    return .failure(.message("\(args[i]) requires a value (only 127.0.0.1 is permitted)"))
                }
                let host = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard host == SidecarConfiguration.loopbackHost else {
                    return .failure(.message("Sidecar binds strictly to 127.0.0.1 (loopback-only); refusing '\(host)'"))
                }
                i += 2
            case "--port":
                guard i + 1 < args.count, let parsed = UInt16(args[i + 1]) else {
                    return .failure(.message("--port requires an integer between 0 and 65535"))
                }
                cmd.port = parsed
                i += 2
            case "--mode":
                guard i + 1 < args.count, let mode = NodeOperatingMode(rawValue: args[i + 1].lowercased()) else {
                    return .failure(.message("--mode must be 'dedicated' or 'idle-only'"))
                }
                cmd.operatingMode = mode
                i += 2
            case "--expected-team-id":
                guard i + 1 < args.count else {
                    return .failure(.message("--expected-team-id requires a Team ID"))
                }
                cmd.expectedTeamID = args[i + 1]
                i += 2
            case "--sandbox":
                cmd.sandbox = true
                i += 1
            case "--sandbox-profile":
                guard i + 1 < args.count else {
                    return .failure(.message("--sandbox-profile requires a file path"))
                }
                cmd.sandbox = true
                cmd.sandboxProfilePath = args[i + 1]
                i += 2
            case "--lease-root":
                guard i + 1 < args.count else {
                    return .failure(.message("--lease-root requires a directory path"))
                }
                cmd.leaseDataRoot = args[i + 1]
                i += 2
            default:
                return .failure(.message("Unknown option '\(args[i])'"))
            }
        }

        guard let token = environment["SIDECAR_TOKEN"] else {
            return .failure(.message("SIDECAR_TOKEN environment variable is required and must be non-empty"))
        }
        if let tokenError = SidecarAuth.validateToken(token) {
            return .failure(.message(tokenError.localizedDescription))
        }
        cmd.token = token

        return .success(cmd)
    }
}

/// Parsed `mac-runner worker` arguments + environment configuration.
struct WorkerCommand: Equatable {
    var backendURL: URL
    var apiToken: String
    var accessPolicy: WorkerAccessPolicy = .ownerOnly
    var egressPolicy: EgressPolicy = .dittoRelay
    var driver: WorkerDriverMode = .virtualization
    var sandbox: Bool = false
    var sandboxProfilePath: String?
    var leaseRoot: String = WorkerSandboxConfig.defaultLeaseDataRoot
    var egressRelayHint: String = WorkerSandboxConfig.defaultEgressRelayEndpoint
    var pollIntervalMs: Int = 500
    var heartbeatIntervalSec: Int = 30
    var maxSlots: Int = 2
    var acceptComputeRisks: Bool = false
    var allowDevAttestation: Bool = false
    var selfTestRelay: Bool = false
    var readyFilePath: String?
    var relayTLSCACertPath: String?
    var enableDesktop: Bool = false
    var desktopTunnelPort: UInt16 = 0
    var vmBaseImagePath: String?
    var vmHardwareModelPath: String?
    var vmAuxStoragePath: String?

    static let usage = """
    Usage: DITTO_API_TOKEN=<bearer> mac-runner worker --backend-url <https://... | http://127.0.0.1:...>
                                                      --accept-compute-risks
                                                      [--access-policy owner_only|public_pool]
                                                      [--egress-policy ditto_relay]
                                                      [--driver virtualization|sandboxed-workspace]
                                                      [--enable-desktop] [--desktop-tunnel-port <0-65535>]
                                                      [--vm-base-image <path>] [--vm-hardware-model <path>] [--vm-aux-storage <path>]
                                                      [--sandbox] [--sandbox-profile <path>]
                                                      [--lease-root <path>] [--egress-relay <host:port>]
                                                      [--relay-ca-cert <path>]
                                                      [--poll-interval-ms <N>] [--heartbeat-interval-sec <N>]
                                                      [--max-slots <1|2>] [--ready-file <path>]
                                                      [--self-test-relay] [--allow-dev-attestation]

    Environment:
      DITTO_API_TOKEN  (required) Bearer token for /api/v5/mac-compute/* — env var ONLY, never CLI flags
    """

    static func parse(
        _ args: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<WorkerCommand, CLIParseError> {
        var rawBackendURL: String?
        var accessPolicy: WorkerAccessPolicy = .ownerOnly
        var egressPolicy: EgressPolicy = .dittoRelay
        var driver: WorkerDriverMode = .virtualization
        var sandbox = false
        var sandboxProfilePath: String?
        var leaseRoot = WorkerSandboxConfig.defaultLeaseDataRoot
        var egressRelayHint = WorkerSandboxConfig.defaultEgressRelayEndpoint
        var pollIntervalMs = 500
        var heartbeatIntervalSec = 30
        var maxSlots = 2
        var acceptComputeRisks = false
        var allowDevAttestation = false
        var selfTestRelay = false
        var readyFilePath: String?
        var relayTLSCACertPath: String?
        var enableDesktop = false
        var desktopTunnelPort: UInt16 = 0
        var vmBaseImagePath: String?
        var vmHardwareModelPath: String?
        var vmAuxStoragePath: String?

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--token", "--bearer-token", "--api-token", "--auth-token", "--secret":
                return .failure(.message("DITTO_API_TOKEN must be passed via environment variable only, never as a CLI flag"))
            case "--backend-url":
                guard i + 1 < args.count else {
                    return .failure(.message("--backend-url requires a URL"))
                }
                rawBackendURL = args[i + 1]
                i += 2
            case "--access-policy":
                guard i + 1 < args.count, let parsed = WorkerAccessPolicy(cliValue: args[i + 1]) else {
                    return .failure(.message("--access-policy must be 'owner_only' or 'public_pool'"))
                }
                accessPolicy = parsed
                i += 2
            case "--egress-policy":
                guard i + 1 < args.count else {
                    return .failure(.message("--egress-policy requires a value (ditto_relay)"))
                }
                let rawPolicy = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard let parsed = EgressPolicy(rawValue: rawPolicy) else {
                    return .failure(.message("--egress-policy must be 'ditto_relay' (invalid value '\(args[i + 1])')"))
                }
                do {
                    try parsed.validateForCurrentRuntime()
                } catch {
                    return .failure(.message(error.localizedDescription))
                }
                egressPolicy = parsed
                i += 2
            case "--driver":
                guard i + 1 < args.count, let parsed = WorkerDriverMode(cliValue: args[i + 1]) else {
                    return .failure(.message("--driver must be 'virtualization' or 'sandboxed-workspace'"))
                }
                driver = parsed
                i += 2
            case "--sandbox":
                sandbox = true
                i += 1
            case "--sandbox-profile":
                guard i + 1 < args.count else {
                    return .failure(.message("--sandbox-profile requires a file path"))
                }
                sandbox = true
                sandboxProfilePath = args[i + 1]
                i += 2
            case "--lease-root":
                guard i + 1 < args.count else {
                    return .failure(.message("--lease-root requires a directory path"))
                }
                leaseRoot = args[i + 1]
                i += 2
            case "--egress-relay":
                guard i + 1 < args.count else {
                    return .failure(.message("--egress-relay requires host:port"))
                }
                egressRelayHint = args[i + 1]
                i += 2
            case "--poll-interval-ms":
                guard i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 else {
                    return .failure(.message("--poll-interval-ms requires a positive integer"))
                }
                pollIntervalMs = parsed
                i += 2
            case "--heartbeat-interval-sec":
                guard i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 else {
                    return .failure(.message("--heartbeat-interval-sec requires a positive integer"))
                }
                heartbeatIntervalSec = parsed
                i += 2
            case "--max-slots":
                let maxAllowed = MacOSVMConstants.maxConcurrentMacOSVMs
                guard i + 1 < args.count, let parsed = Int(args[i + 1]), (1...maxAllowed).contains(parsed) else {
                    return .failure(.message("--max-slots must be an integer between 1 and \(maxAllowed)"))
                }
                maxSlots = parsed
                i += 2
            case "--accept-compute-risks":
                acceptComputeRisks = true
                i += 1
            case "--allow-dev-attestation":
                allowDevAttestation = true
                i += 1
            case "--self-test-relay":
                selfTestRelay = true
                i += 1
            case "--ready-file":
                guard i + 1 < args.count else {
                    return .failure(.message("--ready-file requires a file path"))
                }
                readyFilePath = args[i + 1]
                i += 2
            case "--relay-ca-cert":
                guard i + 1 < args.count else {
                    return .failure(.message("--relay-ca-cert requires a PEM/DER certificate file path"))
                }
                relayTLSCACertPath = args[i + 1]
                i += 2
            case "--enable-desktop":
                enableDesktop = true
                i += 1
            case "--desktop-tunnel-port":
                guard i + 1 < args.count, let parsed = UInt16(args[i + 1]) else {
                    return .failure(.message("--desktop-tunnel-port requires an integer between 0 and 65535"))
                }
                desktopTunnelPort = parsed
                i += 2
            case "--vm-base-image":
                guard i + 1 < args.count else {
                    return .failure(.message("--vm-base-image requires a file path"))
                }
                vmBaseImagePath = args[i + 1]
                i += 2
            case "--vm-hardware-model":
                guard i + 1 < args.count else {
                    return .failure(.message("--vm-hardware-model requires a file path"))
                }
                vmHardwareModelPath = args[i + 1]
                i += 2
            case "--vm-aux-storage":
                guard i + 1 < args.count else {
                    return .failure(.message("--vm-aux-storage requires a file path"))
                }
                vmAuxStoragePath = args[i + 1]
                i += 2
            default:
                return .failure(.message("Unknown option '\(arg)'"))
            }
        }

        // Fail-closed validation of egress policy even when using default.
        do {
            try egressPolicy.validateForCurrentRuntime()
        } catch {
            return .failure(.message(error.localizedDescription))
        }

        guard let rawBackendURL = rawBackendURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBackendURL.isEmpty,
              let parsedURL = URL(string: rawBackendURL),
              let scheme = parsedURL.scheme?.lowercased(),
              let host = parsedURL.host?.lowercased(),
              !host.isEmpty else {
            return .failure(.message("--backend-url is required and must be a valid https:// (or loopback http://127.0.0.1:...) URL"))
        }

        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            return .failure(.message("--backend-url must use https:// for non-loopback hosts (plain http:// is allowed only for 127.0.0.1 / localhost / ::1)"))
        }

        guard let rawToken = environment["DITTO_API_TOKEN"],
              !rawToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.message("DITTO_API_TOKEN environment variable is required and must be non-empty"))
        }
        let tokenBytes = Array(rawToken.utf8)
        for byte in tokenBytes {
            if byte == 0x00 || byte == 0x0A || byte == 0x0D {
                return .failure(.message("DITTO_API_TOKEN must not contain NUL or newline characters"))
            }
        }

        if accessPolicy == .publicPool, driver != .virtualization {
            return .failure(.message(WorkerDaemon.publicPoolDriverMessage))
        }
        if accessPolicy == .publicPool, sandboxProfilePath != nil {
            return .failure(.message("--sandbox-profile is not supported with --access-policy public_pool"))
        }
        if accessPolicy == .publicPool, relayTLSCACertPath != nil {
            return .failure(.message("--relay-ca-cert is not supported with --access-policy public_pool"))
        }
        if accessPolicy == .publicPool, enableDesktop {
            return .failure(.message("--enable-desktop is unconditionally forbidden with --access-policy public_pool (owner_only required)"))
        }
        if enableDesktop && sandbox && sandboxProfilePath == nil {
            return .failure(.message("--enable-desktop requires GUI/loopback-tunnel access and cannot be combined with the headless --sandbox outer profile (per-lease terminal jobs still run under Seatbelt)"))
        }

        return .success(WorkerCommand(
            backendURL: parsedURL,
            apiToken: rawToken,
            accessPolicy: accessPolicy,
            egressPolicy: egressPolicy,
            driver: driver,
            sandbox: sandbox,
            sandboxProfilePath: sandboxProfilePath,
            leaseRoot: leaseRoot,
            egressRelayHint: egressRelayHint,
            pollIntervalMs: pollIntervalMs,
            heartbeatIntervalSec: heartbeatIntervalSec,
            maxSlots: maxSlots,
            acceptComputeRisks: acceptComputeRisks,
            allowDevAttestation: allowDevAttestation,
            selfTestRelay: selfTestRelay,
            readyFilePath: readyFilePath,
            relayTLSCACertPath: relayTLSCACertPath,
            enableDesktop: enableDesktop,
            desktopTunnelPort: desktopTunnelPort,
            vmBaseImagePath: vmBaseImagePath,
            vmHardwareModelPath: vmHardwareModelPath,
            vmAuxStoragePath: vmAuxStoragePath
        ))
    }

    func toDaemonConfig() -> WorkerDaemonConfig {
        WorkerDaemonConfig(
            backendURL: backendURL,
            apiToken: apiToken,
            accessPolicy: accessPolicy,
            egressPolicy: egressPolicy,
            driver: driver,
            sandbox: sandbox,
            sandboxProfilePath: sandboxProfilePath,
            leaseRoot: leaseRoot,
            pollIntervalMs: pollIntervalMs,
            heartbeatIntervalSec: heartbeatIntervalSec,
            maxSlots: maxSlots,
            operatorConsent: acceptComputeRisks ? MacComputeConsentInput.standard() : nil,
            allowDevAttestation: allowDevAttestation,
            selfTestRelay: selfTestRelay,
            readyFilePath: readyFilePath,
            relayTLSCACertPath: relayTLSCACertPath,
            enableDesktop: enableDesktop,
            desktopTunnelPort: desktopTunnelPort,
            vmBaseImagePath: vmBaseImagePath,
            vmHardwareModelPath: vmHardwareModelPath,
            vmAuxStoragePath: vmAuxStoragePath
        )
    }

    /// Extracts `host:port` for the Seatbelt control-plane socket rule from `backendURL`.
    func controlPlaneEndpoint() -> String {
        let host = backendURL.host ?? "api.ditto.network"
        let defaultPort = backendURL.scheme?.lowercased() == "http" ? 80 : 443
        let port = backendURL.port ?? defaultPort
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(formattedHost):\(port)"
    }

    /// Builds the Seatbelt sandbox configuration for `mac-runner worker --sandbox`.
    /// Never sets `allowLoopbackIPC: true`: even for loopback backends, `controlPlaneEndpoint()`
    /// emits a strictly port-scoped `(remote tcp "localhost:<port>")` rule so arbitrary host
    /// loopback services (Postgres, Redis, SSH, local admin APIs) remain denied fail-closed.
    func makeSandboxConfig(workerBinaryPath: String?) -> WorkerSandboxConfig {
        WorkerSandboxConfig(
            leaseDataRoot: leaseRoot,
            egressRelayEndpoint: egressRelayHint,
            controlPlaneEndpoint: controlPlaneEndpoint(),
            workerBinaryPath: workerBinaryPath,
            allowLoopbackIPC: false
        )
    }

    var isLoopbackBackend: Bool {
        guard let host = backendURL.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }
}
