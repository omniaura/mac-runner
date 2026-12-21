import CryptoKit
import Foundation

/// Snapshot of `mac-runner` host protection signals evaluated during lease admission
/// and periodic draining checks.
struct HostProtectionSnapshot: Sendable, Equatable {
    var isManuallyPaused: Bool
    var settings: AppSettings
    var powerState: PowerState?
    var availableDiskBytes: Int64?
    var currentResourceUsage: RunnerResourceUsage
    var now: Date
    var calendar: Calendar

    init(
        isManuallyPaused: Bool = false,
        settings: AppSettings = .default,
        powerState: PowerState? = nil,
        availableDiskBytes: Int64? = nil,
        currentResourceUsage: RunnerResourceUsage = .zero,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        self.isManuallyPaused = isManuallyPaused
        self.settings = settings
        self.powerState = powerState
        self.availableDiskBytes = availableDiskBytes
        self.currentResourceUsage = currentResourceUsage
        self.now = now
        self.calendar = calendar
    }

    /// Evaluates all host protection guards and returns every active reason why new
    /// compute leases must be rejected (or active leases drained).
    func activeProtectionReasons() -> [LeaseRejectionReason] {
        var reasons: [LeaseRejectionReason] = []

        if isManuallyPaused {
            reasons.append(.hostPaused)
        }

        if AutoPausePolicy.isBatteryLow(settings: settings, power: powerState) {
            reasons.append(.lowBattery)
        }

        if settings.quietHours?.isActive(at: now, calendar: calendar) == true {
            reasons.append(.quietHours)
        }

        if let available = availableDiskBytes {
            let minimumBytes = Int64(max(1, settings.minimumFreeDiskSpaceGB)) * 1_073_741_824
            if available < minimumBytes {
                reasons.append(.diskPressure)
            }
        }

        let exceeded = settings.resourceAlerts.exceeded(by: currentResourceUsage)
        if !exceeded.isEmpty {
            reasons.append(.resourceAlertActive)
        }

        return reasons
    }
}

/// Machine-readable reason why a lease was rejected or drained.
enum LeaseRejectionReason: String, Codable, Sendable, Equatable, CaseIterable {
    case hostPaused = "host-paused"
    case lowBattery = "low-battery"
    case quietHours = "quiet-hours"
    case diskPressure = "disk-pressure"
    case resourceAlertActive = "resource-alert-active"
    case noAvailableVMSlots = "no-available-vm-slots"
    case invalidSecurityPolicy = "invalid-security-policy"
    case invalidQuota = "invalid-quota"
    case vmProvisioningFailed = "vm-provisioning-failed"
}

/// Result of evaluating whether a new lease may be admitted.
enum LeaseAdmissionDecision: Sendable, Equatable {
    case admitted
    case rejected(reasons: [LeaseRejectionReason])

    var isAdmitted: Bool {
        if case .admitted = self { return true }
        return false
    }

    var rejectionReasons: [LeaseRejectionReason] {
        switch self {
        case .admitted: return []
        case .rejected(let reasons): return reasons
        }
    }
}

/// Request from an external scheduler / miner adapter to lease an isolated macOS VM.
struct ComputeLeaseRequest: Codable, Sendable, Equatable {
    var leaseID: UUID
    var tenantID: String
    var workloadType: String
    var vmProfile: VMProfile
    var durationSeconds: TimeInterval
    var requestedAt: Date

    init(
        leaseID: UUID = UUID(),
        tenantID: String,
        workloadType: String = "macos-compute",
        vmProfile: VMProfile,
        durationSeconds: TimeInterval = 3600,
        requestedAt: Date = Date()
    ) {
        self.leaseID = leaseID
        self.tenantID = tenantID
        self.workloadType = workloadType
        self.vmProfile = vmProfile
        self.durationSeconds = max(60, durationSeconds)
        self.requestedAt = requestedAt
    }
}

/// Lifecycle state of a compute lease.
enum ComputeLeaseStatus: String, Codable, Sendable, Equatable {
    case active
    case draining
    case completed
    case terminated
    case rejected
}

/// Active or completed lease record tracked by `LeaseManager`.
struct ComputeLease: Identifiable, Codable, Sendable, Equatable {
    var id: UUID { leaseID }
    let leaseID: UUID
    let tenantID: String
    let workloadType: String
    let vmID: UUID?
    let vmName: String
    var status: ComputeLeaseStatus
    let admittedAt: Date
    let expiresAt: Date
    var drainedAt: Date?
    var completedAt: Date?
    var terminationReason: String?
    var rejectionReasons: [LeaseRejectionReason]
}

/// Canonical unsigned payload for a `LeaseReceipt` signed by the node's attestation key.
struct LeaseReceiptPayload: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var nodeId: String
    var leaseId: UUID
    var tenantId: String
    var workloadType: String
    var vmId: UUID?
    var status: ComputeLeaseStatus
    var admittedAt: Date
    var expiresAt: Date
    var completedAt: Date?
    var terminationReason: String?
    var rejectionReasons: [LeaseRejectionReason]
    var keyBacking: AttestationKeyBacking
    var issuedAt: Date

    static let currentSchemaVersion = 1

    func canonicalJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// Signed JSON receipt emitted on lease admission, draining, completion, or rejection.
/// External validators / adapters can verify this contract directly using the node's public key.
struct LeaseReceipt: Codable, Sendable, Equatable {
    var payload: LeaseReceiptPayload
    var publicKeyBase64: String
    var signatureAlgorithm: String
    var signatureBase64: String

    static func verify(_ receipt: LeaseReceipt) -> Bool {
        guard receipt.signatureAlgorithm == AttestationReport.defaultSignatureAlgorithm,
              let data = try? receipt.payload.canonicalJSONData() else {
            return false
        }
        guard HardwareAttestationService.verifySignature(
            data: data,
            signatureBase64: receipt.signatureBase64,
            publicKeyBase64: receipt.publicKeyBase64
        ) else {
            return false
        }
        guard let pubData = Data(base64Encoded: receipt.publicKeyBase64) else {
            return false
        }
        let expectedHex = SHA256.hash(data: pubData).prefix(16).map { String(format: "%02x", $0) }.joined()
        return receipt.payload.nodeId == "node-\(expectedHex)"
    }
}

/// Transport-agnostic JSON status contract for external compute-network adapters.
struct ComputeNodeStatus: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var timestamp: Date
    var nodeId: String
    var operatingMode: NodeOperatingMode
    var admittingLeases: Bool
    var blockedReasons: [LeaseRejectionReason]
    var activeLeases: [ComputeLease]
    var vmSlots: VMSlotSummary
    var capabilities: HostCapabilities

    static let currentSchemaVersion = 1
}

/// Manages compute leases on top of `MacOSVMManager`, enforcing `mac-runner` host
/// protections (pause/resume, low battery, quiet hours, disk pressure, resource alerts)
/// and emitting signed `LeaseReceipt`s.
actor LeaseManager {
    private let vmManager: MacOSVMManager
    private let attestationService: HardwareAttestationService
    private let diskCleanupHandler: (@Sendable () async -> Void)?

    private var leases: [UUID: ComputeLease] = [:]
    private var inFlightLeaseIDs: Set<UUID> = []
    /// Rejected leases whose VM teardown failed and must be retried automatically by enforcement.
    private var pendingCleanupVMIDs: [UUID: UUID] = [:]
    private var lastProtectionSnapshot: HostProtectionSnapshot
    private var operatingMode: NodeOperatingMode

    init(
        vmManager: MacOSVMManager,
        attestationService: HardwareAttestationService = HardwareAttestationService(),
        operatingMode: NodeOperatingMode = .dedicated,
        initialProtection: HostProtectionSnapshot = HostProtectionSnapshot(),
        diskCleanupHandler: (@Sendable () async -> Void)? = nil
    ) {
        self.vmManager = vmManager
        self.attestationService = attestationService
        self.operatingMode = operatingMode
        self.lastProtectionSnapshot = initialProtection
        self.diskCleanupHandler = diskCleanupHandler
    }

    // MARK: - Host Protection & Admission

    func updateProtectionSnapshot(_ snapshot: HostProtectionSnapshot) {
        lastProtectionSnapshot = snapshot
    }

    func setOperatingMode(_ mode: NodeOperatingMode) {
        operatingMode = mode
    }

    func setManuallyPaused(_ paused: Bool) {
        lastProtectionSnapshot.isManuallyPaused = paused
    }

    /// Evaluates whether a lease request can be admitted under the current host protection state
    /// and Apple Silicon 2-VM slot ceiling.
    func evaluateAdmission(
        for request: ComputeLeaseRequest,
        protection: HostProtectionSnapshot? = nil
    ) async -> LeaseAdmissionDecision {
        let snapshot = protection ?? lastProtectionSnapshot
        var reasons = snapshot.activeProtectionReasons()

        let available = await vmManager.availableSlotCount()
        if available <= 0 {
            reasons.append(.noAvailableVMSlots)
        }

        do {
            try request.vmProfile.securityPolicy.validateForMultiTenant()
        } catch {
            reasons.append(.invalidSecurityPolicy)
        }

        do {
            try request.vmProfile.quota.validate()
        } catch {
            reasons.append(.invalidQuota)
        }

        return reasons.isEmpty ? .admitted : .rejected(reasons: reasons)
    }

    /// Requests a new isolated macOS VM lease. Returns a signed `LeaseReceipt` whether
    /// admitted or rejected so external schedulers get an auditable response.
    ///
    /// Note: External callers that do not pass `protection:` rely on the latest snapshot
    /// pushed via `updateProtectionSnapshot(_:)` (which `RunnerManager` updates on each
    /// status poll and on `pauseAll()`/`resumeAll()`).
    func requestLease(
        _ request: ComputeLeaseRequest,
        protection: HostProtectionSnapshot? = nil
    ) async throws -> (lease: ComputeLease, receipt: LeaseReceipt) {
        let snapshot = protection ?? lastProtectionSnapshot
        lastProtectionSnapshot = snapshot

        // Idempotency / duplicate lease guard: never overwrite an existing lease record.
        if let existing = leases[request.leaseID] {
            let receipt = try signReceipt(for: existing, issuedAt: snapshot.now)
            return (existing, receipt)
        }
        if inFlightLeaseIDs.contains(request.leaseID) {
            let duplicate = ComputeLease(
                leaseID: request.leaseID,
                tenantID: request.tenantID,
                workloadType: request.workloadType,
                vmID: nil,
                vmName: request.vmProfile.name,
                status: .rejected,
                admittedAt: snapshot.now,
                expiresAt: snapshot.now,
                completedAt: snapshot.now,
                terminationReason: "duplicate-in-flight-lease-id",
                rejectionReasons: [.vmProvisioningFailed]
            )
            let receipt = try signReceipt(for: duplicate, issuedAt: snapshot.now)
            return (duplicate, receipt)
        }

        inFlightLeaseIDs.insert(request.leaseID)
        defer { inFlightLeaseIDs.remove(request.leaseID) }

        let decision = await evaluateAdmission(for: request, protection: snapshot)
        guard decision.isAdmitted else {
            let rejected = ComputeLease(
                leaseID: request.leaseID,
                tenantID: request.tenantID,
                workloadType: request.workloadType,
                vmID: nil,
                vmName: request.vmProfile.name,
                status: .rejected,
                admittedAt: snapshot.now,
                expiresAt: snapshot.now,
                completedAt: snapshot.now,
                terminationReason: decision.rejectionReasons.map(\.rawValue).joined(separator: ","),
                rejectionReasons: decision.rejectionReasons
            )
            leases[rejected.leaseID] = rejected
            let receipt = try signReceipt(for: rejected, issuedAt: snapshot.now)
            return (rejected, receipt)
        }

        // Provision & boot ephemeral macOS VM; destroy provisional VM if startup fails.
        var createdVMID: UUID?
        let vm: VMInstance
        do {
            let created = try await vmManager.createVM(profile: request.vmProfile, leaseID: request.leaseID)
            createdVMID = created.id
            vm = try await vmManager.startVM(namedOrID: created.id.uuidString)
        } catch {
            var retainedVMID: UUID? = nil
            if let provisionalID = createdVMID {
                do {
                    try await vmManager.destroyVM(namedOrID: provisionalID.uuidString, force: true)
                } catch {
                    retainedVMID = provisionalID
                }
            }
            if let retainedVMID {
                pendingCleanupVMIDs[request.leaseID] = retainedVMID
            }
            let failed = ComputeLease(
                leaseID: request.leaseID,
                tenantID: request.tenantID,
                workloadType: request.workloadType,
                vmID: retainedVMID,
                vmName: request.vmProfile.name,
                status: .rejected,
                admittedAt: snapshot.now,
                expiresAt: snapshot.now,
                completedAt: retainedVMID == nil ? snapshot.now : nil,
                terminationReason: error.localizedDescription,
                rejectionReasons: [.vmProvisioningFailed]
            )
            leases[failed.leaseID] = failed
            let receipt = try signReceipt(for: failed, issuedAt: snapshot.now)
            return (failed, receipt)
        }

        // Re-check latest host protections after async VM boot suspension so a concurrent
        // pause/battery/disk event cannot be bypassed by an in-flight boot.
        let postBootReasons = lastProtectionSnapshot.activeProtectionReasons()
        if !postBootReasons.isEmpty {
            var retainedVMID: UUID? = nil
            do {
                try await vmManager.destroyVM(namedOrID: vm.id.uuidString, force: true)
            } catch {
                retainedVMID = vm.id
            }
            if let retainedVMID {
                pendingCleanupVMIDs[request.leaseID] = retainedVMID
            }
            let rejected = ComputeLease(
                leaseID: request.leaseID,
                tenantID: request.tenantID,
                workloadType: request.workloadType,
                vmID: retainedVMID,
                vmName: vm.name,
                status: .rejected,
                admittedAt: lastProtectionSnapshot.now,
                expiresAt: lastProtectionSnapshot.now,
                completedAt: retainedVMID == nil ? lastProtectionSnapshot.now : nil,
                terminationReason: postBootReasons.map(\.rawValue).joined(separator: ","),
                rejectionReasons: postBootReasons
            )
            leases[rejected.leaseID] = rejected
            let receipt = try signReceipt(for: rejected, issuedAt: lastProtectionSnapshot.now)
            return (rejected, receipt)
        }

        let lease = ComputeLease(
            leaseID: request.leaseID,
            tenantID: request.tenantID,
            workloadType: request.workloadType,
            vmID: vm.id,
            vmName: vm.name,
            status: .active,
            admittedAt: snapshot.now,
            expiresAt: snapshot.now.addingTimeInterval(request.durationSeconds),
            rejectionReasons: []
        )
        leases[lease.leaseID] = lease
        let receipt = try signReceipt(for: lease, issuedAt: snapshot.now)
        return (lease, receipt)
    }

    /// Evaluates host protections against active leases:
    /// - When any host protection is active (paused, low battery, quiet hours, disk pressure,
    ///   resource alerts), transitions `.active` leases to `.draining`.
    /// - If `terminateDrainingImmediately` is true (e.g. critical battery/disk pressure),
    ///   stops & wipes both `.active` and already-`.draining` VMs and emits signed termination receipts.
    /// - When disk pressure is present, invokes `diskCleanupHandler` if configured.
    @discardableResult
    func enforceHostProtections(
        _ snapshot: HostProtectionSnapshot,
        terminateDrainingImmediately: Bool = false
    ) async throws -> [LeaseReceipt] {
        lastProtectionSnapshot = snapshot

        // Always retry any cleanup-pending VMs from prior failed teardowns.
        for (leaseID, vmID) in pendingCleanupVMIDs {
            do {
                try await vmManager.destroyVM(namedOrID: vmID.uuidString, force: true)
                pendingCleanupVMIDs.removeValue(forKey: leaseID)
                if var lease = leases[leaseID] {
                    lease.completedAt = snapshot.now
                    leases[leaseID] = lease
                }
            } catch MacOSVMError.vmNotFound {
                pendingCleanupVMIDs.removeValue(forKey: leaseID)
                if var lease = leases[leaseID] {
                    lease.completedAt = snapshot.now
                    leases[leaseID] = lease
                }
            } catch {
                // Keep in pendingCleanupVMIDs for the next enforcement pass.
            }
        }

        let reasons = snapshot.activeProtectionReasons()
        guard !reasons.isEmpty else { return [] }

        if reasons.contains(.diskPressure), let diskCleanupHandler {
            await diskCleanupHandler()
        }

        let reasonText = reasons.map(\.rawValue).joined(separator: ",")
        var receipts: [LeaseReceipt] = []

        let targetIDs = leases.values
            .filter { lease in
                if terminateDrainingImmediately {
                    return lease.status == .active || lease.status == .draining
                }
                return lease.status == .active
            }
            .map(\.leaseID)

        for id in targetIDs {
            guard var lease = leases[id] else { continue }
            lease.status = .draining
            if lease.drainedAt == nil {
                lease.drainedAt = snapshot.now
            }
            lease.terminationReason = reasonText
            leases[id] = lease

            if terminateDrainingImmediately {
                let (_, receipt) = try await terminateLease(
                    leaseID: id,
                    reason: reasonText,
                    completedNormally: false,
                    at: snapshot.now
                )
                receipts.append(receipt)
            } else {
                receipts.append(try signReceipt(for: lease, issuedAt: snapshot.now))
            }
        }

        return receipts
    }

    /// Completes or terminates a lease, tearing down and wiping its ephemeral VM.
    /// Propagates VM teardown failures before recording terminal status so failed
    /// teardowns remain retryable.
    func terminateLease(
        leaseID: UUID,
        reason: String? = nil,
        completedNormally: Bool = true,
        at timestamp: Date = Date()
    ) async throws -> (lease: ComputeLease, receipt: LeaseReceipt) {
        guard var lease = leases[leaseID] else {
            throw MacOSVMError.vmNotFound(leaseID.uuidString)
        }

        if let vmID = lease.vmID {
            do {
                try await vmManager.destroyVM(namedOrID: vmID.uuidString, force: !completedNormally)
            } catch MacOSVMError.vmNotFound {
                // Already destroyed; safe to finalize lease.
            }
        }

        pendingCleanupVMIDs.removeValue(forKey: leaseID)
        lease.status = completedNormally ? .completed : .terminated
        lease.completedAt = timestamp
        if let reason {
            lease.terminationReason = reason
        }
        leases[leaseID] = lease

        let receipt = try signReceipt(for: lease, issuedAt: timestamp)
        return (lease, receipt)
    }

    func activeLeases() -> [ComputeLease] {
        leases.values
            .filter { $0.status == .active || $0.status == .draining }
            .sorted { $0.admittedAt < $1.admittedAt }
    }

    func lease(id: UUID) -> ComputeLease? {
        leases[id]
    }

    // MARK: - Signed Receipts & Status Contract

    func signReceipt(for lease: ComputeLease, issuedAt: Date = Date()) throws -> LeaseReceipt {
        let nodeId = try attestationService.nodeID()
        let backing = try attestationService.keyBacking
        let pubBase64 = try attestationService.publicKeyBase64()

        let payload = LeaseReceiptPayload(
            schemaVersion: LeaseReceiptPayload.currentSchemaVersion,
            nodeId: nodeId,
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
            keyBacking: backing,
            issuedAt: issuedAt
        )

        let data = try payload.canonicalJSONData()
        let sig = try attestationService.sign(data: data)

        return LeaseReceipt(
            payload: payload,
            publicKeyBase64: pubBase64,
            signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
            signatureBase64: sig
        )
    }

    /// Builds a transport-agnostic `ComputeNodeStatus` snapshot ready for JSON serialization.
    func nodeStatus(protection: HostProtectionSnapshot? = nil) async throws -> ComputeNodeStatus {
        let snapshot = protection ?? lastProtectionSnapshot
        let slots = await vmManager.slotSummary()
        var blocked = snapshot.activeProtectionReasons()
        if slots.availableSlots <= 0 {
            blocked.append(.noAvailableVMSlots)
        }

        let capabilities = HardwareProbeService.collectCapabilities(
            activeVMSlots: slots.activeSlots,
            configuredMaxVMSlots: slots.maxSlots,
            operatingMode: operatingMode
        )

        return ComputeNodeStatus(
            schemaVersion: ComputeNodeStatus.currentSchemaVersion,
            timestamp: snapshot.now,
            nodeId: try attestationService.nodeID(),
            operatingMode: operatingMode,
            admittingLeases: blocked.isEmpty,
            blockedReasons: blocked,
            activeLeases: activeLeases(),
            vmSlots: slots,
            capabilities: capabilities
        )
    }
}

/// High-level facade bundling `MacOSVMManager`, `LeaseManager`, and `HardwareAttestationService`
/// so future compute-network adapters (e.g. a miner/validator bridge) can plug directly into
/// `mac-runner` without forking it.
final class ComputeNode: Sendable {
    let vmManager: MacOSVMManager
    let leaseManager: LeaseManager
    let attestationService: HardwareAttestationService

    init(
        vmManager: MacOSVMManager = MacOSVMManager(),
        attestationService: HardwareAttestationService = HardwareAttestationService(),
        operatingMode: NodeOperatingMode = .dedicated,
        initialProtection: HostProtectionSnapshot = HostProtectionSnapshot(),
        diskCleanupHandler: (@Sendable () async -> Void)? = nil
    ) {
        self.vmManager = vmManager
        self.attestationService = attestationService
        self.leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attestationService,
            operatingMode: operatingMode,
            initialProtection: initialProtection,
            diskCleanupHandler: diskCleanupHandler
        )
    }

    /// Produces a signed hardware probe + attestation report.
    func probe(
        includeBenchmark: Bool = true,
        challengeNonce: String? = nil,
        operatingMode: NodeOperatingMode = .dedicated,
        skipMetalBenchmark: Bool = false
    ) async throws -> ProbeReport {
        let slots = await vmManager.slotSummary()
        let capabilities = HardwareProbeService.collectCapabilities(
            activeVMSlots: slots.activeSlots,
            configuredMaxVMSlots: slots.maxSlots,
            operatingMode: operatingMode
        )
        let benchmark = includeBenchmark
            ? HardwareProbeService.runBenchmark(skipMetal: skipMetalBenchmark)
            : nil
        let attestation = try attestationService.attest(
            capabilities: capabilities,
            benchmark: benchmark,
            challengeNonce: challengeNonce
        )
        return ProbeReport(
            schemaVersion: ProbeReport.currentSchemaVersion,
            timestamp: Date(),
            capabilities: capabilities,
            benchmark: benchmark,
            attestation: attestation
        )
    }
}
