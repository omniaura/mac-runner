import Foundation

/// Apple Silicon macOS virtualization hardware & security constants.
enum MacOSVMConstants {
    /// Apple Silicon hardware license & Virtualization.framework limit:
    /// at most 2 concurrent macOS guest VMs per host.
    static let maxConcurrentMacOSVMs = 2

    /// Minimum supported macOS guest major version (Sonoma / 14+) for
    /// paravirtualized Metal GPU & Apple Silicon compute workloads.
    static let minimumGuestMacOSMajorVersion = 14

    /// Default conservative multi-tenant resource quotas (32 GiB APFS disk cap default).
    static let defaultVCPUs = 4
    static let defaultMemoryBytes: UInt64 = 8 * 1_073_741_824       // 8 GiB
    static let defaultDiskBytes: UInt64 = 32 * 1_073_741_824        // 32 GiB

    static let minimumVCPUs = 2
    static let maximumVCPUs = 64
    static let minimumMemoryBytes: UInt64 = 2 * 1_073_741_824       // 2 GiB
    static let maximumMemoryBytes: UInt64 = 256 * 1_073_741_824     // 256 GiB
    static let minimumDiskBytes: UInt64 = 16 * 1_073_741_824        // 16 GiB
    static let maximumDiskBytes: UInt64 = 2_048 * 1_073_741_824     // 2 TiB

    /// Default graceful shutdown timeout before force-killing a guest VM.
    static let defaultGracefulShutdownTimeoutSeconds: TimeInterval = 30
}

/// Resource limits enforced on a single macOS VM instance.
struct VMQuota: Codable, Sendable, Equatable {
    var vcpus: Int
    var memoryBytes: UInt64
    var diskBytes: UInt64

    static let `default` = VMQuota(
        vcpus: MacOSVMConstants.defaultVCPUs,
        memoryBytes: MacOSVMConstants.defaultMemoryBytes,
        diskBytes: MacOSVMConstants.defaultDiskBytes
    )

    init(
        vcpus: Int = MacOSVMConstants.defaultVCPUs,
        memoryBytes: UInt64 = MacOSVMConstants.defaultMemoryBytes,
        diskBytes: UInt64 = MacOSVMConstants.defaultDiskBytes
    ) {
        self.vcpus = vcpus
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
    }

    /// Validates quota bounds against multi-tenant safety ceilings and host capacity.
    func validate(
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws {
        let maxAllowedCPUs = max(MacOSVMConstants.minimumVCPUs, min(MacOSVMConstants.maximumVCPUs, hostPhysicalCPUs))
        guard (MacOSVMConstants.minimumVCPUs...maxAllowedCPUs).contains(vcpus) else {
            throw MacOSVMError.invalidQuota(
                "vcpus (\(vcpus)) must be between \(MacOSVMConstants.minimumVCPUs) and \(maxAllowedCPUs)"
            )
        }
        let maxAllowedMemory = max(MacOSVMConstants.minimumMemoryBytes, min(MacOSVMConstants.maximumMemoryBytes, hostMemoryBytes))
        guard (MacOSVMConstants.minimumMemoryBytes...maxAllowedMemory).contains(memoryBytes) else {
            throw MacOSVMError.invalidQuota(
                "memoryBytes (\(memoryBytes)) must be between \(MacOSVMConstants.minimumMemoryBytes) and \(maxAllowedMemory)"
            )
        }
        guard (MacOSVMConstants.minimumDiskBytes...MacOSVMConstants.maximumDiskBytes).contains(diskBytes) else {
            throw MacOSVMError.invalidQuota(
                "diskBytes (\(diskBytes)) must be between \(MacOSVMConstants.minimumDiskBytes) and \(MacOSVMConstants.maximumDiskBytes)"
            )
        }
    }
}

/// Strict multi-tenant security policy for a macOS VM.
///
/// By default, host folder mounts and clipboard sharing are strictly disabled,
/// ephemeral disks are wiped on teardown, and guest networking is isolated from
/// the host LAN. Tier 2 Confidential mode additionally removes all host inspection
/// surfaces (serial console logging, framebuffer capture) and requires in-guest
/// encrypted storage, an in-guest E2E tunnel, and zeroizing secure wipe on teardown.
struct VMSecurityPolicy: Codable, Sendable, Equatable {
    /// Multi-tenant VMs must never mount host directories into the guest.
    var allowHostFolderMounts: Bool
    var allowClipboardSharing: Bool
    var wipeEphemeralDiskOnTeardown: Bool
    var networkPolicy: VMNetworkPolicy

    /// Tier 2 confidentiality controls (backward-compatible defaults for Tier 1 callers).
    var allowSerialConsoleLogging: Bool
    var allowHostFramebufferCapture: Bool
    var requireInGuestEncryptedStorage: Bool
    var requireInGuestE2ETunnel: Bool
    var secureWipeOnTeardown: Bool

    /// Explicit opt-in interactive macOS desktop mode (display + USB keyboard + pointer/trackpad HID).
    /// Strictly permitted ONLY for `owner_only` nodes; unconditionally rejected for `public_pool`
    /// and Tier 2 Confidential leases!
    var allowInteractiveDesktop: Bool

    static let strictMultiTenant = VMSecurityPolicy(
        allowHostFolderMounts: false,
        allowClipboardSharing: false,
        wipeEphemeralDiskOnTeardown: true,
        networkPolicy: .egressTunnelDefault,
        allowSerialConsoleLogging: true,
        allowHostFramebufferCapture: true,
        requireInGuestEncryptedStorage: false,
        requireInGuestE2ETunnel: false,
        secureWipeOnTeardown: false,
        allowInteractiveDesktop: false
    )

    /// Tier 2 Confidential VM lockdown preset ("Operators can't fuck with renters").
    /// Defaults to `.egressTunnelDefault` (`VZFileHandleNetworkDeviceAttachment` + Ditto Egress Relay).
    static let tier2Confidential = VMSecurityPolicy(
        allowHostFolderMounts: false,
        allowClipboardSharing: false,
        wipeEphemeralDiskOnTeardown: true,
        networkPolicy: .egressTunnelDefault,
        allowSerialConsoleLogging: false,
        allowHostFramebufferCapture: false,
        requireInGuestEncryptedStorage: true,
        requireInGuestE2ETunnel: true,
        secureWipeOnTeardown: true,
        allowInteractiveDesktop: false
    )

    /// Explicit opt-in `owner_only` Interactive Desktop preset.
    /// Attaches paravirtualized macOS Metal GPU display (`VZMacGraphicsDeviceConfiguration`) +
    /// USB keyboard (`VZUSBKeyboardConfiguration`) + screen-coordinate pointer / trackpad HID,
    /// while keeping zero host folder mounts, zero clipboard sharing, zero serial ports, and
    /// mandatory Ditto Egress Relay userspace networking.
    /// NEVER eligible for `public_pool` or Tier 2 Confidential leases.
    static let ownerInteractiveDesktop = VMSecurityPolicy(
        allowHostFolderMounts: false,
        allowClipboardSharing: false,
        wipeEphemeralDiskOnTeardown: true,
        networkPolicy: .egressTunnelDefault,
        allowSerialConsoleLogging: false,
        allowHostFramebufferCapture: true,
        requireInGuestEncryptedStorage: false,
        requireInGuestE2ETunnel: false,
        secureWipeOnTeardown: true,
        allowInteractiveDesktop: true
    )

    /// `owner_only` Interactive Desktop preset with an explicit egress tunnel configuration.
    static func ownerInteractiveDesktop(egressTunnel: EgressTunnelConfig) -> VMSecurityPolicy {
        VMSecurityPolicy(
            allowHostFolderMounts: false,
            allowClipboardSharing: false,
            wipeEphemeralDiskOnTeardown: true,
            networkPolicy: VMNetworkPolicy(mode: .egressTunnel, egressTunnel: egressTunnel, useUserspaceBridge: true),
            allowSerialConsoleLogging: false,
            allowHostFramebufferCapture: true,
            requireInGuestEncryptedStorage: false,
            requireInGuestE2ETunnel: false,
            secureWipeOnTeardown: true,
            allowInteractiveDesktop: true
        )
    }

    /// Tier 2 Confidential preset paired with an explicit egress tunnel so renter traffic
    /// never leaks the operator's IP.
    static func tier2Confidential(egressTunnel: EgressTunnelConfig) -> VMSecurityPolicy {
        VMSecurityPolicy(
            allowHostFolderMounts: false,
            allowClipboardSharing: false,
            wipeEphemeralDiskOnTeardown: true,
            networkPolicy: VMNetworkPolicy(mode: .egressTunnel, egressTunnel: egressTunnel, useUserspaceBridge: true),
            allowSerialConsoleLogging: false,
            allowHostFramebufferCapture: false,
            requireInGuestEncryptedStorage: true,
            requireInGuestE2ETunnel: true,
            secureWipeOnTeardown: true,
            allowInteractiveDesktop: false
        )
    }

    init(
        allowHostFolderMounts: Bool = false,
        allowClipboardSharing: Bool = false,
        wipeEphemeralDiskOnTeardown: Bool = true,
        networkPolicy: VMNetworkPolicy = .egressTunnelDefault,
        allowSerialConsoleLogging: Bool = true,
        allowHostFramebufferCapture: Bool = true,
        requireInGuestEncryptedStorage: Bool = false,
        requireInGuestE2ETunnel: Bool = false,
        secureWipeOnTeardown: Bool = false,
        allowInteractiveDesktop: Bool = false
    ) {
        self.allowHostFolderMounts = allowHostFolderMounts
        self.allowClipboardSharing = allowClipboardSharing
        self.wipeEphemeralDiskOnTeardown = wipeEphemeralDiskOnTeardown
        self.networkPolicy = networkPolicy
        self.allowSerialConsoleLogging = allowSerialConsoleLogging
        self.allowHostFramebufferCapture = allowHostFramebufferCapture
        self.requireInGuestEncryptedStorage = requireInGuestEncryptedStorage
        self.requireInGuestE2ETunnel = requireInGuestE2ETunnel
        self.secureWipeOnTeardown = secureWipeOnTeardown
        self.allowInteractiveDesktop = allowInteractiveDesktop
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowHostFolderMounts = try c.decodeIfPresent(Bool.self, forKey: .allowHostFolderMounts) ?? false
        allowClipboardSharing = try c.decodeIfPresent(Bool.self, forKey: .allowClipboardSharing) ?? false
        wipeEphemeralDiskOnTeardown = try c.decodeIfPresent(Bool.self, forKey: .wipeEphemeralDiskOnTeardown) ?? true
        networkPolicy = try c.decodeIfPresent(VMNetworkPolicy.self, forKey: .networkPolicy) ?? .egressTunnelDefault
        allowSerialConsoleLogging = try c.decodeIfPresent(Bool.self, forKey: .allowSerialConsoleLogging) ?? true
        allowHostFramebufferCapture = try c.decodeIfPresent(Bool.self, forKey: .allowHostFramebufferCapture) ?? true
        requireInGuestEncryptedStorage = try c.decodeIfPresent(Bool.self, forKey: .requireInGuestEncryptedStorage) ?? false
        requireInGuestE2ETunnel = try c.decodeIfPresent(Bool.self, forKey: .requireInGuestE2ETunnel) ?? false
        secureWipeOnTeardown = try c.decodeIfPresent(Bool.self, forKey: .secureWipeOnTeardown) ?? false
        allowInteractiveDesktop = try c.decodeIfPresent(Bool.self, forKey: .allowInteractiveDesktop) ?? false
    }

    /// True when all Tier 2 VM lockdown invariants are satisfied (including zero host NAT
    /// and strictly zero interactive desktop / HID / framebuffer surfaces).
    var isTier2LockdownCompliant: Bool {
        !allowHostFolderMounts &&
            !allowClipboardSharing &&
            wipeEphemeralDiskOnTeardown &&
            networkPolicy.attachmentKind != .hostNAT &&
            !allowSerialConsoleLogging &&
            !allowHostFramebufferCapture &&
            !allowInteractiveDesktop &&
            requireInGuestEncryptedStorage &&
            requireInGuestE2ETunnel &&
            secureWipeOnTeardown
    }

    func validateForMultiTenant() throws {
        guard !allowHostFolderMounts else {
            throw MacOSVMError.securityPolicyViolation("Host folder mounts are forbidden in multi-tenant macOS VMs")
        }
        guard !allowClipboardSharing else {
            throw MacOSVMError.securityPolicyViolation("Clipboard sharing is forbidden in multi-tenant macOS VMs")
        }
        if allowInteractiveDesktop && !allowHostFramebufferCapture {
            throw MacOSVMError.securityPolicyViolation("Interactive desktop requires allowHostFramebufferCapture == true")
        }
        try networkPolicy.validate()
        guard networkPolicy.attachmentKind != .hostNAT else {
            throw MacOSVMError.securityPolicyViolation(
                "VZNATNetworkDeviceAttachment (host vmnet NAT / isolated mode) is unconditionally forbidden in multi-tenant and Tier 2 VMs; use egress-tunnel (VZFileHandleNetworkDeviceAttachment) or none (air-gapped)"
            )
        }
    }

    /// Strict validation against a worker access policy: `public_pool` MUST fail-closed on any
    /// interactive desktop, HID input, or host framebuffer capture surface.
    func validate(forAccessPolicy accessPolicy: WorkerAccessPolicy) throws {
        try validateForMultiTenant()
        if accessPolicy == .publicPool {
            guard !allowInteractiveDesktop else {
                throw MacOSVMError.securityPolicyViolation(
                    "Interactive desktop mode (allowInteractiveDesktop) is unconditionally forbidden in public_pool"
                )
            }
            guard !allowHostFramebufferCapture else {
                throw MacOSVMError.securityPolicyViolation(
                    "Host framebuffer capture (allowHostFramebufferCapture) is unconditionally forbidden in public_pool"
                )
            }
            try validateForTier2Confidential()
        }
    }

    /// Strict validation for Tier 2 Confidential leases.
    func validateForTier2Confidential(requireEgressTunnel: Bool = false) throws {
        try validateForMultiTenant()
        guard networkPolicy.attachmentKind != .hostNAT else {
            throw MacOSVMError.securityPolicyViolation(
                "VZNATNetworkDeviceAttachment is unconditionally forbidden in Tier 2 confidential VMs"
            )
        }
        guard !allowSerialConsoleLogging else {
            throw MacOSVMError.securityPolicyViolation("Serial console logging to host is forbidden in Tier 2 confidential VMs")
        }
        guard !allowHostFramebufferCapture else {
            throw MacOSVMError.securityPolicyViolation("Host framebuffer capture is forbidden in Tier 2 confidential VMs")
        }
        guard !allowInteractiveDesktop else {
            throw MacOSVMError.securityPolicyViolation("Interactive desktop / HID input is unconditionally forbidden in Tier 2 confidential VMs")
        }
        guard requireInGuestEncryptedStorage else {
            throw MacOSVMError.securityPolicyViolation("Tier 2 confidential VMs require in-guest encrypted storage")
        }
        guard requireInGuestE2ETunnel else {
            throw MacOSVMError.securityPolicyViolation("Tier 2 confidential VMs require an in-guest E2E encrypted tunnel")
        }
        guard wipeEphemeralDiskOnTeardown && secureWipeOnTeardown else {
            throw MacOSVMError.securityPolicyViolation("Tier 2 confidential VMs require secure zeroizing wipe on teardown")
        }
        if requireEgressTunnel && networkPolicy.mode != .egressTunnel {
            throw MacOSVMError.securityPolicyViolation("Tier 2 egress tunnel enforcement requires networkPolicy.mode == .egressTunnel")
        }
    }
}

/// Configuration profile describing how to provision a macOS VM.
struct VMProfile: Codable, Sendable, Equatable {
    var name: String
    /// Path to the base macOS disk image (`.img`, `.raw`, `.asif`, or `.bundle`) to clone via APFS CoW.
    var baseImagePath: String
    /// Optional path to a base auxiliary storage / NVRAM image to clone alongside the disk.
    var auxiliaryStorageTemplatePath: String?
    /// Optional path to serialized `VZMacHardwareModel.dataRepresentation` for the base image.
    var hardwareModelPath: String?
    var quota: VMQuota
    var securityPolicy: VMSecurityPolicy
    /// Enable paravirtualized Metal GPU (`VZMacGraphicsDeviceConfiguration`) for ML / MLX / Xcode.
    var enableParavirtualizedGPU: Bool
    /// Minimum macOS guest major version expected in the base image (must be >= 14).
    var guestMacOSMajorVersion: Int
    /// Display geometry for paravirtualized Metal graphics device.
    var displayWidthPixels: Int
    var displayHeightPixels: Int
    var displayPixelsPerInch: Int

    init(
        name: String,
        baseImagePath: String,
        auxiliaryStorageTemplatePath: String? = nil,
        hardwareModelPath: String? = nil,
        quota: VMQuota = .default,
        securityPolicy: VMSecurityPolicy = .strictMultiTenant,
        enableParavirtualizedGPU: Bool = true,
        guestMacOSMajorVersion: Int = MacOSVMConstants.minimumGuestMacOSMajorVersion,
        displayWidthPixels: Int = 1920,
        displayHeightPixels: Int = 1080,
        displayPixelsPerInch: Int = 144
    ) {
        self.name = name
        self.baseImagePath = baseImagePath
        self.auxiliaryStorageTemplatePath = auxiliaryStorageTemplatePath
        self.hardwareModelPath = hardwareModelPath
        self.quota = quota
        self.securityPolicy = securityPolicy
        self.enableParavirtualizedGPU = enableParavirtualizedGPU
        self.guestMacOSMajorVersion = guestMacOSMajorVersion
        self.displayWidthPixels = displayWidthPixels
        self.displayHeightPixels = displayHeightPixels
        self.displayPixelsPerInch = displayPixelsPerInch
    }

    func validate(
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 64,
              !trimmed.contains(".."),
              trimmed.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil else {
            throw MacOSVMError.invalidProfile("VM name '\(name)' must be 1-64 characters starting with alphanumeric, containing only letters, digits, '.', '_', '-', and no '..'")
        }
        try Self.validateHostFilePath(baseImagePath, field: "baseImagePath")
        if let auxPath = auxiliaryStorageTemplatePath, !auxPath.isEmpty {
            try Self.validateHostFilePath(auxPath, field: "auxiliaryStorageTemplatePath")
        }
        if let modelPath = hardwareModelPath, !modelPath.isEmpty {
            try Self.validateHostFilePath(modelPath, field: "hardwareModelPath")
        }
        guard guestMacOSMajorVersion >= MacOSVMConstants.minimumGuestMacOSMajorVersion else {
            throw MacOSVMError.unsupportedGuestOS(
                "macOS \(guestMacOSMajorVersion) is below the minimum supported guest version macOS \(MacOSVMConstants.minimumGuestMacOSMajorVersion)"
            )
        }
        try quota.validate(hostPhysicalCPUs: hostPhysicalCPUs, hostMemoryBytes: hostMemoryBytes)
        try securityPolicy.validateForMultiTenant()
    }

    private static func validateHostFilePath(_ path: String, field: String) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MacOSVMError.invalidProfile("\(field) must not be empty")
        }
        guard trimmed.hasPrefix("/"),
              !trimmed.contains("\0"),
              !URL(fileURLWithPath: trimmed).pathComponents.contains("..") else {
            throw MacOSVMError.invalidProfile("\(field) must be a canonical absolute path without '..' traversal")
        }
    }
}

/// Lifecycle state of an ephemeral macOS VM instance.
enum VMState: String, Codable, Sendable, Equatable {
    case created
    case starting
    case running
    case stopping
    case stopped
    case failed
    case destroyed

    /// Whether this VM currently holds one of the 2 Apple Silicon macOS VM hardware slots.
    var occupiesHardwareSlot: Bool {
        switch self {
        case .starting, .running, .stopping:
            return true
        case .created, .stopped, .failed, .destroyed:
            return false
        }
    }

    var icon: String {
        switch self {
        case .running: return "●"
        case .starting, .stopping: return "◐"
        case .created, .stopped: return "○"
        case .failed: return "⚠️"
        case .destroyed: return "✕"
        }
    }
}

/// Live resource metrics for a running VM instance.
struct VMResourceMetrics: Codable, Sendable, Equatable {
    var cpuPercent: Double
    var memoryBytes: UInt64
    var diskBytes: UInt64
    var uptimeSeconds: TimeInterval

    static let zero = VMResourceMetrics(cpuPercent: 0, memoryBytes: 0, diskBytes: 0, uptimeSeconds: 0)
}

/// Persistent metadata for a managed ephemeral macOS VM.
struct VMInstance: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    var name: String
    var profile: VMProfile
    var state: VMState
    var workspaceDirectory: String
    var ephemeralDiskPath: String
    var auxiliaryStoragePath: String?
    var cloneMethod: APFSCloneMethod
    var createdAt: Date
    var startedAt: Date?
    var stoppedAt: Date?
    var leaseID: UUID?
    var ownerPID: Int32?
    var lastError: String?

    init(
        id: UUID = UUID(),
        name: String,
        profile: VMProfile,
        state: VMState = .created,
        workspaceDirectory: String,
        ephemeralDiskPath: String,
        auxiliaryStoragePath: String? = nil,
        cloneMethod: APFSCloneMethod = .apfsClonefile,
        createdAt: Date = Date(),
        startedAt: Date? = nil,
        stoppedAt: Date? = nil,
        leaseID: UUID? = nil,
        ownerPID: Int32? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.profile = profile
        self.state = state
        self.workspaceDirectory = workspaceDirectory
        self.ephemeralDiskPath = ephemeralDiskPath
        self.auxiliaryStoragePath = auxiliaryStoragePath
        self.cloneMethod = cloneMethod
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.stoppedAt = stoppedAt
        self.leaseID = leaseID
        self.ownerPID = ownerPID
        self.lastError = lastError
    }
}

/// Summary of macOS VM slot usage on the host.
struct VMSlotSummary: Codable, Sendable, Equatable {
    var activeSlots: Int
    var maxSlots: Int
    var totalVMs: Int
    var runningVMNames: [String]

    var availableSlots: Int {
        max(0, maxSlots - activeSlots)
    }
}

/// Errors thrown by the macOS VM isolation backend.
enum MacOSVMError: LocalizedError, Equatable {
    case unsupportedHost(String)
    case unsupportedGuestOS(String)
    case invalidProfile(String)
    case invalidQuota(String)
    case securityPolicyViolation(String)
    case slotLimitReached(active: Int, limit: Int)
    case vmNotFound(String)
    case duplicateVMName(String)
    case invalidStateTransition(name: String, from: VMState, action: String)
    case baseImageNotFound(String)
    case cloneFailed(source: String, destination: String, reason: String)
    case cleanupFailed(path: String, reason: String)
    case driverError(String)
    case networkIsolationFailed(String)
    case foreignProcessOwner(name: String, ownerPID: Int32)
    case diskQuotaExceeded(usedBytes: UInt64, limitBytes: UInt64)
    case hostHeadroomExceeded(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedHost(let msg):
            return "Unsupported host for macOS virtualization: \(msg)"
        case .unsupportedGuestOS(let msg):
            return "Unsupported macOS guest OS: \(msg)"
        case .invalidProfile(let msg):
            return "Invalid VM profile: \(msg)"
        case .invalidQuota(let msg):
            return "Invalid VM quota: \(msg)"
        case .securityPolicyViolation(let msg):
            return "Security policy violation: \(msg)"
        case .slotLimitReached(let active, let limit):
            return "Apple Silicon macOS VM concurrency limit reached (\(active)/\(limit) active slots)"
        case .vmNotFound(let id):
            return "VM '\(id)' not found"
        case .duplicateVMName(let name):
            return "A VM named '\(name)' already exists"
        case .invalidStateTransition(let name, let from, let action):
            return "Cannot \(action) VM '\(name)' while in state '\(from.rawValue)'"
        case .baseImageNotFound(let path):
            return "Base VM image not found at '\(path)'"
        case .cloneFailed(let source, let destination, let reason):
            return "Failed to clone VM disk from '\(source)' to '\(destination)': \(reason)"
        case .cleanupFailed(let path, let reason):
            return "Failed to wipe ephemeral VM storage at '\(path)': \(reason)"
        case .driverError(let msg):
            return "VM driver error: \(msg)"
        case .networkIsolationFailed(let msg):
            return "Network isolation failed: \(msg)"
        case .foreignProcessOwner(let name, let ownerPID):
            return "VM '\(name)' is currently owned by active process PID \(ownerPID); stop it from the owning process first"
        case .diskQuotaExceeded(let usedBytes, let limitBytes):
            return "VM ephemeral disk usage (\(usedBytes) bytes) exceeded quota cap (\(limitBytes) bytes)"
        case .hostHeadroomExceeded(let msg):
            return "Host headroom policy exceeded: \(msg)"
        }
    }
}
