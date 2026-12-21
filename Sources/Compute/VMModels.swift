import Foundation

/// Apple Silicon macOS virtualization hardware & security constants.
enum MacOSVMConstants {
    /// Apple Silicon hardware license & Virtualization.framework limit:
    /// at most 2 concurrent macOS guest VMs per host.
    static let maxConcurrentMacOSVMs = 2

    /// Minimum supported macOS guest major version (Sonoma / 14+) for
    /// paravirtualized Metal GPU & Apple Silicon compute workloads.
    static let minimumGuestMacOSMajorVersion = 14

    /// Default conservative multi-tenant resource quotas.
    static let defaultVCPUs = 4
    static let defaultMemoryBytes: UInt64 = 8 * 1_073_741_824       // 8 GiB
    static let defaultDiskBytes: UInt64 = 64 * 1_073_741_824        // 64 GiB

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
/// the host LAN.
struct VMSecurityPolicy: Codable, Sendable, Equatable {
    /// Multi-tenant VMs must never mount host directories into the guest.
    var allowHostFolderMounts: Bool
    var allowClipboardSharing: Bool
    var wipeEphemeralDiskOnTeardown: Bool
    var networkPolicy: VMNetworkPolicy

    static let strictMultiTenant = VMSecurityPolicy(
        allowHostFolderMounts: false,
        allowClipboardSharing: false,
        wipeEphemeralDiskOnTeardown: true,
        networkPolicy: .isolatedDefault
    )

    init(
        allowHostFolderMounts: Bool = false,
        allowClipboardSharing: Bool = false,
        wipeEphemeralDiskOnTeardown: Bool = true,
        networkPolicy: VMNetworkPolicy = .isolatedDefault
    ) {
        self.allowHostFolderMounts = allowHostFolderMounts
        self.allowClipboardSharing = allowClipboardSharing
        self.wipeEphemeralDiskOnTeardown = wipeEphemeralDiskOnTeardown
        self.networkPolicy = networkPolicy
    }

    func validateForMultiTenant() throws {
        guard !allowHostFolderMounts else {
            throw MacOSVMError.securityPolicyViolation("Host folder mounts are forbidden in multi-tenant macOS VMs")
        }
        guard !allowClipboardSharing else {
            throw MacOSVMError.securityPolicyViolation("Clipboard sharing is forbidden in multi-tenant macOS VMs")
        }
        try networkPolicy.validate()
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
              trimmed.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw MacOSVMError.invalidProfile("VM name '\(name)' may only contain letters, digits, '.', '_', and '-'")
        }
        guard !baseImagePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MacOSVMError.invalidProfile("baseImagePath must not be empty")
        }
        guard guestMacOSMajorVersion >= MacOSVMConstants.minimumGuestMacOSMajorVersion else {
            throw MacOSVMError.unsupportedGuestOS(
                "macOS \(guestMacOSMajorVersion) is below the minimum supported guest version macOS \(MacOSVMConstants.minimumGuestMacOSMajorVersion)"
            )
        }
        try quota.validate(hostPhysicalCPUs: hostPhysicalCPUs, hostMemoryBytes: hostMemoryBytes)
        try securityPolicy.validateForMultiTenant()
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
        }
    }
}
