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
    var thermalState: HostThermalLevel
    var interactiveUserIdleSeconds: TimeInterval?
    var guardrails: HostGuardrailPolicy
    var now: Date
    var calendar: Calendar

    init(
        isManuallyPaused: Bool = false,
        settings: AppSettings = .default,
        powerState: PowerState? = nil,
        availableDiskBytes: Int64? = nil,
        currentResourceUsage: RunnerResourceUsage = .zero,
        thermalState: HostThermalLevel = .nominal,
        interactiveUserIdleSeconds: TimeInterval? = nil,
        guardrails: HostGuardrailPolicy = .default,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        self.isManuallyPaused = isManuallyPaused
        self.settings = settings
        self.powerState = powerState
        self.availableDiskBytes = availableDiskBytes
        self.currentResourceUsage = currentResourceUsage
        self.thermalState = thermalState
        self.interactiveUserIdleSeconds = interactiveUserIdleSeconds
        self.guardrails = guardrails
        self.now = now
        self.calendar = calendar
    }

    /// Captures a live host protection snapshot including macOS thermal state and interactive user idle time.
    static func live(
        isManuallyPaused: Bool = false,
        settings: AppSettings = .default,
        powerState: PowerState? = PowerSourceMonitor.readCurrentState(),
        availableDiskBytes: Int64? = nil,
        currentResourceUsage: RunnerResourceUsage = .zero,
        guardrails: HostGuardrailPolicy = .default,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> HostProtectionSnapshot {
        HostProtectionSnapshot(
            isManuallyPaused: isManuallyPaused,
            settings: settings,
            powerState: powerState,
            availableDiskBytes: availableDiskBytes,
            currentResourceUsage: currentResourceUsage,
            thermalState: HostGuardrailProbe.currentThermalLevel(),
            interactiveUserIdleSeconds: HostGuardrailProbe.secondsSinceLastUserInput(),
            guardrails: guardrails,
            now: now,
            calendar: calendar
        )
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

        if thermalState >= guardrails.pauseOnThermalLevel {
            reasons.append(.thermalPressure)
        }

        if guardrails.isInteractiveUserActive(idleSeconds: interactiveUserIdleSeconds) {
            reasons.append(.hostUserActive)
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
    case thermalPressure = "thermal-pressure"
    case hostUserActive = "host-user-active"
    case hostHeadroomExceeded = "host-headroom-exceeded"
    case diskQuotaExceeded = "disk-quota-exceeded"
    case noAvailableVMSlots = "no-available-vm-slots"
    case invalidSecurityPolicy = "invalid-security-policy"
    case invalidQuota = "invalid-quota"
    case vmProvisioningFailed = "vm-provisioning-failed"
    case securityTierNotMet = "security-tier-not-met"
    case antiTamperDebuggerDetected = "anti-tamper-debugger-detected"
    case egressTunnelRequired = "egress-tunnel-required"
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

    /// Terminal leases are final: their status is never rewritten or signed as a different outcome.
    var isTerminal: Bool {
        switch self {
        case .active, .draining: return false
        case .completed, .terminated, .rejected: return true
        }
    }
}

enum LeaseError: LocalizedError, Equatable {
    case alreadyFinal(leaseID: UUID, status: ComputeLeaseStatus)

    var errorDescription: String? {
        switch self {
        case .alreadyFinal(let leaseID, let status):
            return "Lease \(leaseID.uuidString) is already \(status.rawValue) and cannot change."
        }
    }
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
    var securityTier: SecurityTier
    /// Stamped `true` ONLY when local dev override bypassed Tier 2 admission gates.
    var devOverride: Bool
    var issuedAt: Date

    static let currentSchemaVersion = 2

    init(
        schemaVersion: Int = LeaseReceiptPayload.currentSchemaVersion,
        nodeId: String,
        leaseId: UUID,
        tenantId: String,
        workloadType: String,
        vmId: UUID?,
        status: ComputeLeaseStatus,
        admittedAt: Date,
        expiresAt: Date,
        completedAt: Date? = nil,
        terminationReason: String? = nil,
        rejectionReasons: [LeaseRejectionReason] = [],
        keyBacking: AttestationKeyBacking,
        securityTier: SecurityTier = .tier1Standard,
        devOverride: Bool = false,
        issuedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.nodeId = nodeId
        self.leaseId = leaseId
        self.tenantId = tenantId
        self.workloadType = workloadType
        self.vmId = vmId
        self.status = status
        self.admittedAt = admittedAt
        self.expiresAt = expiresAt
        self.completedAt = completedAt
        self.terminationReason = terminationReason
        self.rejectionReasons = rejectionReasons
        self.keyBacking = keyBacking
        self.securityTier = securityTier
        self.devOverride = devOverride
        self.issuedAt = issuedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        nodeId = try c.decode(String.self, forKey: .nodeId)
        leaseId = try c.decode(UUID.self, forKey: .leaseId)
        tenantId = try c.decode(String.self, forKey: .tenantId)
        workloadType = try c.decode(String.self, forKey: .workloadType)
        vmId = try c.decodeIfPresent(UUID.self, forKey: .vmId)
        status = try c.decode(ComputeLeaseStatus.self, forKey: .status)
        admittedAt = try c.decode(Date.self, forKey: .admittedAt)
        expiresAt = try c.decode(Date.self, forKey: .expiresAt)
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        terminationReason = try c.decodeIfPresent(String.self, forKey: .terminationReason)
        rejectionReasons = try c.decodeIfPresent([LeaseRejectionReason].self, forKey: .rejectionReasons) ?? []
        keyBacking = try c.decode(AttestationKeyBacking.self, forKey: .keyBacking)
        securityTier = try c.decodeIfPresent(SecurityTier.self, forKey: .securityTier) ?? .tier1Standard
        devOverride = try c.decodeIfPresent(Bool.self, forKey: .devOverride) ?? false
        issuedAt = try c.decode(Date.self, forKey: .issuedAt)
    }

    /// Explicit cryptographic domain separator preventing cross-protocol signature replay
    /// between `AttestationReport` (raw JSON) and `LeaseReceipt` payloads.
    static let signingDomainPrefix = "mac-runner:lease-receipt:v2\n"

    func canonicalJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    func domainSeparatedSigningData() throws -> Data {
        var data = Data(Self.signingDomainPrefix.utf8)
        data.append(try canonicalJSONData())
        return data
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
        guard receipt.payload.schemaVersion >= 1,
              receipt.payload.schemaVersion <= LeaseReceiptPayload.currentSchemaVersion,
              receipt.signatureAlgorithm == AttestationReport.defaultSignatureAlgorithm,
              let data = try? receipt.payload.domainSeparatedSigningData() else {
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

/// Transport-agnostic JSON status contract for external compute-network adapters
/// and Ditto enrollment/heartbeat admission checks.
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
    var hostSecurityPosture: HostSecurityPosture?

    static let currentSchemaVersion = 2
}

/// Manages compute leases on top of `MacOSVMManager`, enforcing `mac-runner` host
/// protections (pause/resume, low battery, quiet hours, disk pressure, resource alerts),
/// Tier 2 Confidential admission gates + runtime anti-tamper guards, and emitting signed `LeaseReceipt`s.
actor LeaseManager {
    private let vmManager: MacOSVMManager
    private let attestationService: HardwareAttestationService
    private let diskCleanupHandler: (@Sendable () async -> Void)?
    private let antiTamper: any AntiTamperChecking
    private let postureProvider: (@Sendable () -> HostSecurityPosture)?

    private var leases: [UUID: ComputeLease] = [:]
    private var inFlightLeaseIDs: Set<UUID> = []
    /// In-flight VM hardware slot + resource reservations keyed by leaseID, held while a
    /// lease is between admission and `startVM` completion. Keying by `leaseID` lets us
    /// reconcile against `vmManager.activeSlotOccupancy()` without double-counting VMs that
    /// have already transitioned to `.starting` inside `vmManager`.
    private var reservedInFlightQuotas: [UUID: VMQuota] = [:]
    /// Rejected leases whose VM teardown failed and must be retried automatically by enforcement.
    private var pendingCleanupVMIDs: [UUID: UUID] = [:]
    private var lastProtectionSnapshot: HostProtectionSnapshot
    /// Set only by `setManuallyPaused(_:)`, so no snapshot can lift an explicit pause.
    private var isExplicitlyPaused = false
    private var operatingMode: NodeOperatingMode
    private var securityTier: SecurityTier
    private var expectedTeamID: String?
    private var requireEgressTunnelForTier2: Bool
    private var allowUnverifiedLocalDev: Bool
    private var guardrails: HostGuardrailPolicy
    private var receiptSignerOverride: (@Sendable (ComputeLease, Date) throws -> LeaseReceipt)?

    init(
        vmManager: MacOSVMManager,
        attestationService: HardwareAttestationService = HardwareAttestationService(),
        operatingMode: NodeOperatingMode = .dedicated,
        securityTier: SecurityTier = .tier1Standard,
        expectedTeamID: String? = nil,
        requireEgressTunnelForTier2: Bool = false,
        allowUnverifiedLocalDev: Bool = false,
        guardrails: HostGuardrailPolicy = .default,
        antiTamper: any AntiTamperChecking = AntiTamperGuard(),
        postureProvider: (@Sendable () -> HostSecurityPosture)? = nil,
        initialProtection: HostProtectionSnapshot = HostProtectionSnapshot(),
        diskCleanupHandler: (@Sendable () async -> Void)? = nil
    ) {
        self.vmManager = vmManager
        self.attestationService = attestationService
        self.operatingMode = operatingMode
        self.securityTier = securityTier
        self.expectedTeamID = expectedTeamID
        self.requireEgressTunnelForTier2 = requireEgressTunnelForTier2
        self.allowUnverifiedLocalDev = allowUnverifiedLocalDev
        self.guardrails = guardrails
        self.antiTamper = antiTamper
        self.postureProvider = postureProvider
        var snap = initialProtection
        snap.guardrails = guardrails
        self.lastProtectionSnapshot = snap
        self.diskCleanupHandler = diskCleanupHandler

        if securityTier >= .tier2Confidential && !allowUnverifiedLocalDev {
            _ = antiTamper.enableDenyAttach(forceInTests: false)
        }
    }

    // MARK: - Host Protection & Admission

    func updateProtectionSnapshot(_ snapshot: HostProtectionSnapshot) {
        lastProtectionSnapshot = applyingExplicitPause(to: snapshot)
    }

    private func applyingExplicitPause(to snapshot: HostProtectionSnapshot) -> HostProtectionSnapshot {
        guard isExplicitlyPaused else { return snapshot }
        var paused = snapshot
        paused.isManuallyPaused = true
        return paused
    }

    func updateGuardrails(_ policy: HostGuardrailPolicy) {
        guardrails = policy
        lastProtectionSnapshot.guardrails = policy
    }

    func setOperatingMode(_ mode: NodeOperatingMode) {
        operatingMode = mode
    }

    func setManuallyPaused(_ paused: Bool) {
        isExplicitlyPaused = paused
        lastProtectionSnapshot.isManuallyPaused = paused
    }

    func setReceiptSignerOverride(_ override: (@Sendable (ComputeLease, Date) throws -> LeaseReceipt)?) {
        receiptSignerOverride = override
    }

    /// Reconciles `vmManager` active slot occupancy with `LeaseManager`'s synchronous
    /// `reservedInFlightQuotas` without double-counting VMs already in `.starting`.
    private func reconciledOccupancy(
        from occupancy: (maxSlots: Int, slots: [(leaseID: UUID?, vcpus: Int, memoryBytes: UInt64)])
    ) -> (maxSlots: Int, occupiedSlots: Int, allocatedVCPUs: Int, allocatedMemoryBytes: UInt64) {
        var occupiedSlots = reservedInFlightQuotas.count
        var allocatedVCPUs = reservedInFlightQuotas.values.reduce(0) { $0 + $1.vcpus }
        var allocatedMemoryBytes = reservedInFlightQuotas.values.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }

        for slot in occupancy.slots {
            if let leaseID = slot.leaseID, reservedInFlightQuotas[leaseID] != nil {
                continue
            }
            occupiedSlots += 1
            allocatedVCPUs += slot.vcpus
            allocatedMemoryBytes = allocatedMemoryBytes &+ slot.memoryBytes
        }
        return (occupancy.maxSlots, occupiedSlots, allocatedVCPUs, allocatedMemoryBytes)
    }

    /// Evaluates whether a lease request can be admitted under the current host protection state,
    /// Apple Silicon 2-VM slot ceiling, and configured `SecurityTier` (fail-closed for Tier 2+).
    func evaluateAdmission(
        for request: ComputeLeaseRequest,
        protection: HostProtectionSnapshot? = nil
    ) async -> LeaseAdmissionDecision {
        let snapshot = applyingExplicitPause(to: protection ?? lastProtectionSnapshot)
        var reasons = snapshot.activeProtectionReasons()

        let rawOccupancy = await vmManager.activeSlotOccupancy()
        let occupancy = reconciledOccupancy(from: rawOccupancy)
        if occupancy.occupiedSlots >= occupancy.maxSlots {
            reasons.append(.noAvailableVMSlots)
        }

        if securityTier >= .tier2Confidential {
            if antiTamper.isDebuggerAttached() && !allowUnverifiedLocalDev {
                reasons.append(.antiTamperDebuggerDetected)
            }

            if requireEgressTunnelForTier2 && request.vmProfile.securityPolicy.networkPolicy.mode != .egressTunnel {
                reasons.append(.egressTunnelRequired)
            }

            do {
                try request.vmProfile.securityPolicy.validateForTier2Confidential(
                    requireEgressTunnel: requireEgressTunnelForTier2
                )
            } catch {
                if !reasons.contains(.egressTunnelRequired) {
                    reasons.append(.invalidSecurityPolicy)
                }
            }

            if !allowUnverifiedLocalDev {
                let posture = postureProvider?() ?? HostSecurityVerifier.collectPosture(
                    attestationService: attestationService,
                    antiTamper: antiTamper,
                    enforceDenyAttach: false,
                    vmLockdownCompliant: request.vmProfile.securityPolicy.isTier2LockdownCompliant,
                    expectedTeamID: expectedTeamID
                )
                if !posture.satisfies(securityTier, expectedTeamID: expectedTeamID) {
                    reasons.append(.securityTierNotMet)
                }
            }
        } else {
            do {
                try request.vmProfile.securityPolicy.validateForMultiTenant()
            } catch {
                reasons.append(.invalidSecurityPolicy)
            }
        }

        do {
            try request.vmProfile.quota.validate(
                hostPhysicalCPUs: vmManager.hostPhysicalCPUs,
                hostMemoryBytes: vmManager.hostMemoryBytes
            )
        } catch {
            reasons.append(.invalidQuota)
        }

        // Enforce Gate 3 owner CPU/RAM headroom & per-VM APFS disk cap.
        do {
            try snapshot.guardrails.validateAllocation(
                request.vmProfile.quota,
                hostPhysicalCPUs: vmManager.hostPhysicalCPUs,
                hostMemoryBytes: vmManager.hostMemoryBytes,
                currentlyAllocatedVCPUs: occupancy.allocatedVCPUs,
                currentlyAllocatedMemoryBytes: occupancy.allocatedMemoryBytes
            )
        } catch MacOSVMError.diskQuotaExceeded {
            reasons.append(.diskQuotaExceeded)
        } catch {
            reasons.append(.hostHeadroomExceeded)
        }

        return reasons.isEmpty ? .admitted : .rejected(reasons: reasons)
    }

    /// Periodic anti-tamper health check for active Tier 2 leases.
    /// If `P_TRACED` debugger attachment is detected on an active Tier 2 lease, immediately
    /// force-terminates all active VMs, securely zeroizes ephemeral storage, and emits signed receipts.
    @discardableResult
    func verifyActiveLeasesIntegrity(at timestamp: Date = Date()) async throws -> [LeaseReceipt] {
        guard securityTier >= .tier2Confidential, !allowUnverifiedLocalDev else {
            return []
        }
        guard antiTamper.isDebuggerAttached() else {
            return []
        }

        let liveIDs = leases.values
            .filter { $0.status == .active || $0.status == .draining }
            .map(\.leaseID)

        var receipts: [LeaseReceipt] = []
        for id in liveIDs {
            do {
                let (_, receipt) = try await terminateLease(
                    leaseID: id,
                    reason: LeaseRejectionReason.antiTamperDebuggerDetected.rawValue,
                    completedNormally: false,
                    at: timestamp
                )
                receipts.append(receipt)
            } catch LeaseError.alreadyFinal {
                continue
            }
        }
        return receipts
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
        let snapshot = applyingExplicitPause(to: protection ?? lastProtectionSnapshot)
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

        // Synchronously reserve a slot & quota after `evaluateAdmission` returns, reconciling
        // `vmManager` occupancy against `reservedInFlightQuotas` with zero double-counting so
        // concurrent `requestLease` tasks can neither exceed the 2-VM / headroom cap nor falsely
        // reject a valid 2nd lease while the 1st lease is still booting.
        let rawOccupancyBeforeReserve = await vmManager.activeSlotOccupancy()
        let reconciled = reconciledOccupancy(from: rawOccupancyBeforeReserve)
        let localCommittedSlots = activeLeases().count + reservedInFlightQuotas.count
        guard reconciled.occupiedSlots < reconciled.maxSlots && localCommittedSlots < reconciled.maxSlots else {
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
                terminationReason: LeaseRejectionReason.noAvailableVMSlots.rawValue,
                rejectionReasons: [.noAvailableVMSlots]
            )
            leases[rejected.leaseID] = rejected
            let receipt = try signReceipt(for: rejected, issuedAt: snapshot.now)
            return (rejected, receipt)
        }

        do {
            try snapshot.guardrails.validateAllocation(
                request.vmProfile.quota,
                hostPhysicalCPUs: vmManager.hostPhysicalCPUs,
                hostMemoryBytes: vmManager.hostMemoryBytes,
                currentlyAllocatedVCPUs: reconciled.allocatedVCPUs,
                currentlyAllocatedMemoryBytes: reconciled.allocatedMemoryBytes
            )
        } catch {
            let reason: LeaseRejectionReason = {
                if case MacOSVMError.diskQuotaExceeded = error { return .diskQuotaExceeded }
                return .hostHeadroomExceeded
            }()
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
                terminationReason: reason.rawValue,
                rejectionReasons: [reason]
            )
            leases[rejected.leaseID] = rejected
            let receipt = try signReceipt(for: rejected, issuedAt: snapshot.now)
            return (rejected, receipt)
        }

        reservedInFlightQuotas[request.leaseID] = request.vmProfile.quota
        defer {
            reservedInFlightQuotas.removeValue(forKey: request.leaseID)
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
            let rejectionReason: LeaseRejectionReason
            if case MacOSVMError.slotLimitReached = error {
                rejectionReason = .noAvailableVMSlots
            } else {
                rejectionReason = .vmProvisioningFailed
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
                rejectionReasons: [rejectionReason]
            )
            leases[failed.leaseID] = failed
            let receipt = try signReceipt(for: failed, issuedAt: snapshot.now)
            return (failed, receipt)
        }

        // Re-check latest host protections AND runtime anti-tamper (P_TRACED) after async VM
        // boot suspension so neither a concurrent pause/battery/disk event NOR a debugger
        // attached mid-boot can bypass Tier 2 enforcement.
        var postBootReasons = lastProtectionSnapshot.activeProtectionReasons()
        if securityTier >= .tier2Confidential && !allowUnverifiedLocalDev && antiTamper.isDebuggerAttached() {
            postBootReasons.append(.antiTamperDebuggerDetected)
        }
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
        _ requestedSnapshot: HostProtectionSnapshot,
        terminateDrainingImmediately: Bool = false
    ) async throws -> [LeaseReceipt] {
        let snapshot = applyingExplicitPause(to: requestedSnapshot)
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
        var receipts: [LeaseReceipt] = []

        // Always enforce per-VM APFS disk quota caps on active leases, even when other host signals are nominal.
        // Defer any receipt-signing error until remaining host protections have also been enforced.
        var deferredQuotaError: Error?
        do {
            let quotaReceipts = try await enforceActiveDiskQuotas(
                maxDiskBytesOverride: snapshot.guardrails.maxDiskBytesPerVM,
                at: snapshot.now
            )
            receipts.append(contentsOf: quotaReceipts)
        } catch {
            deferredQuotaError = error
        }

        if reasons.isEmpty {
            if let deferredQuotaError {
                throw deferredQuotaError
            }
            return receipts
        }

        if reasons.contains(.diskPressure), let diskCleanupHandler {
            await diskCleanupHandler()
        }

        let reasonText = reasons.map(\.rawValue).joined(separator: ",")

        let targetIDs = leases.values
            .filter { lease in
                if terminateDrainingImmediately {
                    return lease.status == .active || lease.status == .draining
                }
                return lease.status == .active
            }
            .map(\.leaseID)

        var deferredTeardownError: Error?
        for id in targetIDs {
            guard var lease = leases[id], !lease.status.isTerminal else { continue }
            lease.status = .draining
            if lease.drainedAt == nil {
                lease.drainedAt = snapshot.now
            }
            lease.terminationReason = reasonText
            leases[id] = lease

            if terminateDrainingImmediately {
                do {
                    let (_, receipt) = try await terminateLease(
                        leaseID: id,
                        reason: reasonText,
                        completedNormally: false,
                        at: snapshot.now
                    )
                    receipts.append(receipt)
                } catch LeaseError.alreadyFinal {
                    // Another call finished this lease while its VM was being destroyed.
                    continue
                } catch {
                    // Keep going: one failed teardown must not leave the other leases running. This
                    // one stays `.draining`, so the next enforcement pass retries it.
                    deferredTeardownError = deferredTeardownError ?? error
                }
            } else {
                receipts.append(try signReceipt(for: lease, issuedAt: snapshot.now))
            }
        }

        if let error = deferredQuotaError ?? deferredTeardownError {
            throw error
        }
        return receipts
    }

    /// Inspects every active/draining lease's ephemeral APFS workspace size and immediately
    /// terminates and wipes any lease exceeding its per-VM disk cap.
    @discardableResult
    func enforceActiveDiskQuotas(
        maxDiskBytesOverride: UInt64? = nil,
        at timestamp: Date = Date()
    ) async throws -> [LeaseReceipt] {
        let capOverride = maxDiskBytesOverride ?? guardrails.maxDiskBytesPerVM
        let liveLeases = leases.values.filter { $0.status == .active || $0.status == .draining }
        var evictedReceipts: [LeaseReceipt] = []
        var firstSigningError: Error?

        for lease in liveLeases {
            guard let vmID = lease.vmID,
                  let vm = await vmManager.vm(id: vmID) else {
                continue
            }
            let effectiveLimit = min(vm.profile.quota.diskBytes, capOverride)
            let usedBytes = await vmManager.workspaceDiskUsageBytes(for: vmID)
            if usedBytes > effectiveLimit {
                let quotaReason = "\(LeaseRejectionReason.diskQuotaExceeded.rawValue):used=\(usedBytes),limit=\(effectiveLimit)"
                do {
                    let (_, receipt) = try await terminateLease(
                        leaseID: lease.leaseID,
                        reason: quotaReason,
                        completedNormally: false,
                        at: timestamp
                    )
                    evictedReceipts.append(receipt)
                } catch LeaseError.alreadyFinal {
                    continue
                } catch {
                    // Record teardown retry and surface the over-quota failure to callers
                    // without aborting quota/host-protection enforcement for remaining leases.
                    pendingCleanupVMIDs[lease.leaseID] = vmID
                    if var failedLease = leases[lease.leaseID], !failedLease.status.isTerminal {
                        failedLease.status = .draining
                        if failedLease.drainedAt == nil {
                            failedLease.drainedAt = timestamp
                        }
                        failedLease.terminationReason = "\(quotaReason);teardown-failed=\(error.localizedDescription)"
                        leases[lease.leaseID] = failedLease
                        do {
                            let receipt = try signReceipt(for: failedLease, issuedAt: timestamp)
                            evictedReceipts.append(receipt)
                        } catch let signingError {
                            if firstSigningError == nil {
                                firstSigningError = signingError
                            }
                        }
                    }
                    continue
                }
            }
        }
        if let firstSigningError {
            throw firstSigningError
        }
        return evictedReceipts
    }

    /// Completes or terminates a lease, tearing down and wiping its ephemeral VM.
    /// Propagates VM teardown failures before recording terminal status so failed
    /// teardowns remain retryable. Throws for a lease that already reached a terminal status.
    func terminateLease(
        leaseID: UUID,
        reason: String? = nil,
        completedNormally: Bool = true,
        at timestamp: Date = Date()
    ) async throws -> (lease: ComputeLease, receipt: LeaseReceipt) {
        let current = try liveLease(leaseID)

        if let vmID = current.vmID {
            do {
                try await vmManager.destroyVM(namedOrID: vmID.uuidString, force: !completedNormally)
            } catch MacOSVMError.vmNotFound {
                // Already destroyed; safe to finalize lease.
            }
        }

        // The actor was suspended: another caller may have finalized this lease meanwhile.
        var lease = try liveLease(leaseID)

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

    private func liveLease(_ leaseID: UUID) throws -> ComputeLease {
        guard let lease = leases[leaseID] else {
            throw MacOSVMError.vmNotFound(leaseID.uuidString)
        }
        guard !lease.status.isTerminal else {
            throw LeaseError.alreadyFinal(leaseID: leaseID, status: lease.status)
        }
        return lease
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
        if let receiptSignerOverride {
            return try receiptSignerOverride(lease, issuedAt)
        }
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
            securityTier: securityTier,
            devOverride: securityTier >= .tier2Confidential && allowUnverifiedLocalDev,
            issuedAt: issuedAt
        )

        let data = try payload.domainSeparatedSigningData()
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
        let slots = await vmManager.slotSummary()
        let snapshot = applyingExplicitPause(to: protection ?? lastProtectionSnapshot)
        var blocked = snapshot.activeProtectionReasons()
        if slots.availableSlots <= 0 {
            blocked.append(.noAvailableVMSlots)
        }

        let capabilities = HardwareProbeService.collectCapabilities(
            activeVMSlots: slots.activeSlots,
            configuredMaxVMSlots: slots.maxSlots,
            operatingMode: operatingMode
        )
        let posture = postureProvider?() ?? HostSecurityVerifier.collectPosture(
            attestationService: attestationService,
            antiTamper: antiTamper,
            enforceDenyAttach: false,
            vmLockdownCompliant: true,
            expectedTeamID: expectedTeamID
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
            capabilities: capabilities,
            hostSecurityPosture: posture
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
        let posture = HostSecurityVerifier.collectPosture(
            attestationService: attestationService,
            enforceDenyAttach: false,
            vmLockdownCompliant: true
        )
        let attestation = try attestationService.attest(
            capabilities: capabilities,
            benchmark: benchmark,
            challengeNonce: challengeNonce,
            hostSecurityPosture: posture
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
