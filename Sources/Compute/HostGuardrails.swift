import Foundation
import IOKit

/// Normalized macOS thermal pressure state bridged from `ProcessInfo.ThermalState`.
enum HostThermalLevel: String, Codable, Sendable, Equatable, Comparable, CaseIterable {
    case nominal
    case fair
    case serious
    case critical

    var severityRank: Int {
        switch self {
        case .nominal: return 0
        case .fair: return 1
        case .serious: return 2
        case .critical: return 3
        }
    }

    static func < (lhs: HostThermalLevel, rhs: HostThermalLevel) -> Bool {
        lhs.severityRank < rhs.severityRank
    }

    init(from thermalState: ProcessInfo.ThermalState) {
        switch thermalState {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }

    /// Reads the live macOS thermal pressure state from `ProcessInfo.processInfo.thermalState`.
    static func current() -> HostThermalLevel {
        HostThermalLevel(from: ProcessInfo.processInfo.thermalState)
    }

    /// True when thermal pressure warrants pausing new lease admission and gracefully draining active leases.
    var shouldPauseAdmission: Bool {
        self >= .serious
    }
}

/// Computes remaining allocatable host CPU & RAM after reserving owner headroom.
struct HostVMBudget: Codable, Sendable, Equatable {
    var hostPhysicalCPUs: Int
    var hostMemoryBytes: UInt64
    var reservedCPUs: Int
    var reservedMemoryBytes: UInt64
    var allocatedVCPUs: Int
    var allocatedMemoryBytes: UInt64
    var maxDiskBytesPerVM: UInt64

    var maxAllocatableCPUs: Int {
        max(0, hostPhysicalCPUs - reservedCPUs)
    }

    var maxAllocatableMemoryBytes: UInt64 {
        hostMemoryBytes > reservedMemoryBytes ? (hostMemoryBytes - reservedMemoryBytes) : 0
    }

    var remainingCPUs: Int {
        max(0, maxAllocatableCPUs - allocatedVCPUs)
    }

    var remainingMemoryBytes: UInt64 {
        maxAllocatableMemoryBytes > allocatedMemoryBytes
            ? (maxAllocatableMemoryBytes - allocatedMemoryBytes)
            : 0
    }
}

/// Configurable host-protection guardrails protecting the Mac owner's SSD, CPU, RAM,
/// thermal envelope, and interactive responsiveness during multi-tenant compute hosting.
struct HostGuardrailPolicy: Codable, Sendable, Equatable {
    /// Default hard per-VM APFS disk quota cap (32 GiB).
    static let defaultMaxDiskBytesPerVM: UInt64 = 32 * 1_073_741_824
    /// Default CPU cores always kept free for the Mac owner (2 cores).
    static let defaultReservedHostCPUCores = 2
    /// Default unified RAM always kept free for the Mac owner (4 GiB).
    static let defaultReservedHostMemoryBytes: UInt64 = 4 * 1_073_741_824

    /// Hard per-VM APFS ephemeral disk quota cap in bytes (default 32 GiB).
    var maxDiskBytesPerVM: UInt64
    /// Physical CPU cores reserved exclusively for the Mac owner (default 2).
    var reservedHostCPUCores: Int
    /// Unified memory bytes reserved exclusively for the Mac owner (default 4 GiB).
    var reservedHostMemoryBytes: UInt64
    /// Thermal state at or above which new lease admission pauses and active leases drain (default `.serious`).
    var pauseOnThermalLevel: HostThermalLevel
    /// Optional interactive user activity window (in seconds): if the Mac owner interacted via keyboard/mouse
    /// within the last `interactiveUserActivityThresholdSeconds`, pause new lease admission and drain cleanly.
    var interactiveUserActivityThresholdSeconds: TimeInterval?

    static let `default` = HostGuardrailPolicy(
        maxDiskBytesPerVM: defaultMaxDiskBytesPerVM,
        reservedHostCPUCores: defaultReservedHostCPUCores,
        reservedHostMemoryBytes: defaultReservedHostMemoryBytes,
        pauseOnThermalLevel: .serious,
        interactiveUserActivityThresholdSeconds: nil
    )

    init(
        maxDiskBytesPerVM: UInt64 = HostGuardrailPolicy.defaultMaxDiskBytesPerVM,
        reservedHostCPUCores: Int = HostGuardrailPolicy.defaultReservedHostCPUCores,
        reservedHostMemoryBytes: UInt64 = HostGuardrailPolicy.defaultReservedHostMemoryBytes,
        pauseOnThermalLevel: HostThermalLevel = .serious,
        interactiveUserActivityThresholdSeconds: TimeInterval? = nil
    ) {
        self.maxDiskBytesPerVM = max(1, maxDiskBytesPerVM)
        self.reservedHostCPUCores = max(0, reservedHostCPUCores)
        self.reservedHostMemoryBytes = reservedHostMemoryBytes
        self.pauseOnThermalLevel = pauseOnThermalLevel
        self.interactiveUserActivityThresholdSeconds = interactiveUserActivityThresholdSeconds.map { max(1, $0) }
    }

    /// Computes remaining CPU/RAM budget after subtracting reserved owner headroom and currently active VMs.
    func budget(
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        currentlyAllocatedVCPUs: Int = 0,
        currentlyAllocatedMemoryBytes: UInt64 = 0
    ) -> HostVMBudget {
        HostVMBudget(
            hostPhysicalCPUs: hostPhysicalCPUs,
            hostMemoryBytes: hostMemoryBytes,
            reservedCPUs: reservedHostCPUCores,
            reservedMemoryBytes: reservedHostMemoryBytes,
            allocatedVCPUs: max(0, currentlyAllocatedVCPUs),
            allocatedMemoryBytes: currentlyAllocatedMemoryBytes,
            maxDiskBytesPerVM: maxDiskBytesPerVM
        )
    }

    /// Clamps a requested `VMQuota` to fit within the remaining owner-headroom budget and per-VM disk cap.
    /// Throws `MacOSVMError.hostHeadroomExceeded` if remaining headroom cannot even satisfy minimum VM requirements.
    func clampedQuota(
        _ requested: VMQuota,
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        currentlyAllocatedVCPUs: Int = 0,
        currentlyAllocatedMemoryBytes: UInt64 = 0
    ) throws -> VMQuota {
        let b = budget(
            hostPhysicalCPUs: hostPhysicalCPUs,
            hostMemoryBytes: hostMemoryBytes,
            currentlyAllocatedVCPUs: currentlyAllocatedVCPUs,
            currentlyAllocatedMemoryBytes: currentlyAllocatedMemoryBytes
        )
        guard b.remainingCPUs >= MacOSVMConstants.minimumVCPUs else {
            throw MacOSVMError.hostHeadroomExceeded(
                "Only \(b.remainingCPUs) CPU cores remain after reserving \(reservedHostCPUCores) cores for the Mac owner (minimum VM requires \(MacOSVMConstants.minimumVCPUs))"
            )
        }
        guard b.remainingMemoryBytes >= MacOSVMConstants.minimumMemoryBytes else {
            throw MacOSVMError.hostHeadroomExceeded(
                "Only \(b.remainingMemoryBytes) bytes RAM remain after reserving \(reservedHostMemoryBytes) bytes for the Mac owner (minimum VM requires \(MacOSVMConstants.minimumMemoryBytes))"
            )
        }
        return VMQuota(
            vcpus: min(requested.vcpus, b.remainingCPUs),
            memoryBytes: min(requested.memoryBytes, b.remainingMemoryBytes),
            diskBytes: min(requested.diskBytes, maxDiskBytesPerVM)
        )
    }

    /// Strict admission check verifying that `requested` fits inside remaining owner headroom and per-VM disk cap
    /// without silent over-allocation.
    func validateAllocation(
        _ requested: VMQuota,
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        currentlyAllocatedVCPUs: Int = 0,
        currentlyAllocatedMemoryBytes: UInt64 = 0
    ) throws {
        let b = budget(
            hostPhysicalCPUs: hostPhysicalCPUs,
            hostMemoryBytes: hostMemoryBytes,
            currentlyAllocatedVCPUs: currentlyAllocatedVCPUs,
            currentlyAllocatedMemoryBytes: currentlyAllocatedMemoryBytes
        )
        guard requested.vcpus <= b.remainingCPUs else {
            throw MacOSVMError.hostHeadroomExceeded(
                "Requested \(requested.vcpus) vCPUs exceeds remaining budget of \(b.remainingCPUs) cores (host=\(hostPhysicalCPUs), reserved=\(reservedHostCPUCores), active=\(currentlyAllocatedVCPUs))"
            )
        }
        guard requested.memoryBytes <= b.remainingMemoryBytes else {
            throw MacOSVMError.hostHeadroomExceeded(
                "Requested \(requested.memoryBytes) bytes RAM exceeds remaining budget of \(b.remainingMemoryBytes) bytes (host=\(hostMemoryBytes), reserved=\(reservedHostMemoryBytes), active=\(currentlyAllocatedMemoryBytes))"
            )
        }
        guard requested.diskBytes <= maxDiskBytesPerVM else {
            throw MacOSVMError.diskQuotaExceeded(
                usedBytes: requested.diskBytes,
                limitBytes: maxDiskBytesPerVM
            )
        }
    }

    /// Returns whether interactive user activity should pause compute admission.
    func isInteractiveUserActive(idleSeconds: TimeInterval?) -> Bool {
        guard let threshold = interactiveUserActivityThresholdSeconds,
              let idleSeconds else {
            return false
        }
        return idleSeconds < threshold
    }
}

/// Live host activity & thermal telemetry probe using IOKit `IOHIDSystem` (`HIDIdleTime`)
/// and `ProcessInfo.processInfo.thermalState`.
enum HostGuardrailProbe {
    static func currentThermalLevel() -> HostThermalLevel {
        HostThermalLevel.current()
    }

    /// Reads seconds elapsed since the last local keyboard/mouse/trackpad event via IOKit `IOHIDSystem`.
    /// Returns `nil` in headless/CI environments where `IOHIDSystem` is unavailable.
    static func secondsSinceLastUserInput() -> TimeInterval? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "HIDIdleTime" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }

        if let num = prop as? NSNumber {
            return Double(num.uint64Value) / 1_000_000_000.0
        }
        if let data = prop as? Data, data.count >= 8 {
            let nanos = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            return Double(nanos) / 1_000_000_000.0
        }
        return nil
    }
}
