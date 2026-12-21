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
    var posture: HostSecurityPosture

    static let currentSchemaVersion = 1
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
