import Foundation
import XCTest
@testable import MacRunner

private final class CleanupFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false

    func mark() {
        lock.lock()
        triggered = true
        lock.unlock()
    }

    var wasTriggered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return triggered
    }
}

final class ComputeNodeLeaseTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!
    private var utcCalendar: Calendar!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-lease-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        baseImageURL = tempDir.appendingPathComponent("base.img")
        try Data("macos-base".utf8).write(to: baseImageURL)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        utcCalendar = cal
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeLeaseRequest(name: String) -> ComputeLeaseRequest {
        ComputeLeaseRequest(
            tenantID: "tenant-\(name)",
            workloadType: "mlx-inference",
            vmProfile: VMProfile(
                name: name,
                baseImagePath: baseImageURL.path,
                quota: VMQuota(vcpus: 2, memoryBytes: 4 * 1_073_741_824, diskBytes: 32 * 1_073_741_824),
                securityPolicy: .strictMultiTenant
            ),
            durationSeconds: 1800
        )
    }

    private func makeManager(cleanupFlag: CleanupFlag? = nil) -> (MacOSVMManager, LeaseManager) {
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: tempDir.appendingPathComponent("vms", isDirectory: true)),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attestation = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest", isDirectory: true),
            forceSoftwareFallback: true
        )
        let cleanupHandler: (@Sendable () async -> Void)? = cleanupFlag.map { flag in
            { @Sendable in flag.mark() }
        }
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attestation,
            diskCleanupHandler: cleanupHandler
        )
        return (vmManager, leaseManager)
    }

    func testAdmitsLeaseWhenHealthyAndEmitsVerifiableSignedReceipt() async throws {
        let (_, leaseManager) = makeManager()
        let healthy = HostProtectionSnapshot(
            isManuallyPaused: false,
            settings: AppSettings(pauseOnBattery: true, batteryPauseThreshold: 20, minimumFreeDiskSpaceGB: 50),
            powerState: PowerState(isOnBattery: false, batteryLevel: 100),
            availableDiskBytes: 200 * 1_073_741_824
        )

        let (lease, receipt) = try await leaseManager.requestLease(makeLeaseRequest(name: "lease-1"), protection: healthy)
        XCTAssertEqual(lease.status, .active)
        XCTAssertNotNil(lease.vmID)
        XCTAssertTrue(LeaseReceipt.verify(receipt))
        XCTAssertEqual(receipt.payload.status, .active)
        XCTAssertEqual(receipt.payload.leaseId, lease.leaseID)

        // Status JSON contract
        let status = try await leaseManager.nodeStatus(protection: healthy)
        XCTAssertTrue(status.admittingLeases)
        XCTAssertEqual(status.vmSlots.activeSlots, 1)
        XCTAssertEqual(status.vmSlots.availableSlots, 1)
        XCTAssertEqual(status.activeLeases.count, 1)
    }

    func testRejectsLeaseUnderPauseLowBatteryQuietHoursDiskPressureAndResourceAlerts() async throws {
        let (_, leaseManager) = makeManager()
        let noon = utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 12, minute: 0))!

        // 1. Manual host pause
        let pausedSnap = HostProtectionSnapshot(isManuallyPaused: true, now: noon, calendar: utcCalendar)
        let (pausedLease, pausedReceipt) = try await leaseManager.requestLease(makeLeaseRequest(name: "paused"), protection: pausedSnap)
        XCTAssertEqual(pausedLease.status, .rejected)
        XCTAssertEqual(pausedLease.rejectionReasons, [.hostPaused])
        XCTAssertTrue(LeaseReceipt.verify(pausedReceipt))

        // 2. Low battery
        let lowBatterySnap = HostProtectionSnapshot(
            settings: AppSettings(pauseOnBattery: true, batteryPauseThreshold: 25),
            powerState: PowerState(isOnBattery: true, batteryLevel: 15),
            now: noon,
            calendar: utcCalendar
        )
        let (batLease, _) = try await leaseManager.requestLease(makeLeaseRequest(name: "low-bat"), protection: lowBatterySnap)
        XCTAssertEqual(batLease.status, .rejected)
        XCTAssertTrue(batLease.rejectionReasons.contains(.lowBattery))

        // 3. Quiet hours
        let quietSnap = HostProtectionSnapshot(
            settings: AppSettings(quietHours: QuietHours(enabled: true, start: "11:00", end: "14:00")),
            now: noon,
            calendar: utcCalendar
        )
        let (quietLease, _) = try await leaseManager.requestLease(makeLeaseRequest(name: "quiet"), protection: quietSnap)
        XCTAssertEqual(quietLease.status, .rejected)
        XCTAssertTrue(quietLease.rejectionReasons.contains(.quietHours))

        // 4. Disk pressure
        let diskSnap = HostProtectionSnapshot(
            settings: AppSettings(minimumFreeDiskSpaceGB: 100),
            availableDiskBytes: 40 * 1_073_741_824,
            now: noon,
            calendar: utcCalendar
        )
        let (diskLease, _) = try await leaseManager.requestLease(makeLeaseRequest(name: "disk"), protection: diskSnap)
        XCTAssertEqual(diskLease.status, .rejected)
        XCTAssertTrue(diskLease.rejectionReasons.contains(.diskPressure))

        // 5. Resource alert active
        let alertSnap = HostProtectionSnapshot(
            settings: AppSettings(resourceAlerts: ResourceAlertSettings(enabled: true, cpuPercent: 200, memoryGB: 16)),
            currentResourceUsage: RunnerResourceUsage(cpuPercent: 350, memoryBytes: 4 * 1_073_741_824, processCount: 5, diskBytes: nil),
            now: noon,
            calendar: utcCalendar
        )
        let (alertLease, _) = try await leaseManager.requestLease(makeLeaseRequest(name: "alert"), protection: alertSnap)
        XCTAssertEqual(alertLease.status, .rejected)
        XCTAssertTrue(alertLease.rejectionReasons.contains(.resourceAlertActive))
    }

    func testGracefulDrainingAndDiskCleanupTriggerOnProtectionActivation() async throws {
        let cleanupFlag = CleanupFlag()
        let (vmManager, leaseManager) = makeManager(cleanupFlag: cleanupFlag)
        let healthy = HostProtectionSnapshot(
            settings: AppSettings(pauseOnBattery: true, batteryPauseThreshold: 20, minimumFreeDiskSpaceGB: 100),
            powerState: PowerState(isOnBattery: false, batteryLevel: 100),
            availableDiskBytes: 300 * 1_073_741_824
        )

        let (lease, _) = try await leaseManager.requestLease(makeLeaseRequest(name: "drain-me"), protection: healthy)
        XCTAssertEqual(lease.status, .active)
        let vm = await vmManager.vm(id: lease.vmID!)
        XCTAssertNotNil(vm)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm!.workspaceDirectory))

        // Disk pressure + low battery triggers draining + disk cleanup handler
        let pressure = HostProtectionSnapshot(
            settings: AppSettings(pauseOnBattery: true, batteryPauseThreshold: 20, minimumFreeDiskSpaceGB: 100),
            powerState: PowerState(isOnBattery: true, batteryLevel: 10),
            availableDiskBytes: 25 * 1_073_741_824
        )
        let drainReceipts = try await leaseManager.enforceHostProtections(pressure, terminateDrainingImmediately: true)
        XCTAssertEqual(drainReceipts.count, 1)
        XCTAssertTrue(LeaseReceipt.verify(drainReceipts[0]))
        XCTAssertEqual(drainReceipts[0].payload.status, .terminated)
        XCTAssertTrue(cleanupFlag.wasTriggered)

        // Ephemeral VM workspace was wiped and slot freed
        XCTAssertFalse(FileManager.default.fileExists(atPath: vm!.workspaceDirectory))
        let slots = await vmManager.slotSummary()
        XCTAssertEqual(slots.activeSlots, 0)
        XCTAssertEqual(slots.availableSlots, 2)
    }

    func testDuplicateLeaseIDIsIdempotentAndDrainingCanBeEscalatedToImmediateTermination() async throws {
        let (_, leaseManager) = makeManager()
        let healthy = HostProtectionSnapshot(
            settings: AppSettings(pauseOnBattery: true, batteryPauseThreshold: 20),
            powerState: PowerState(isOnBattery: false, batteryLevel: 100),
            availableDiskBytes: 300 * 1_073_741_824
        )
        let req = makeLeaseRequest(name: "idempotent-vm")
        let (first, _) = try await leaseManager.requestLease(req, protection: healthy)
        XCTAssertEqual(first.status, .active)

        // Retrying the same leaseID returns the existing active lease without overwriting it
        let (retry, retryReceipt) = try await leaseManager.requestLease(req, protection: healthy)
        XCTAssertEqual(retry.status, .active)
        XCTAssertEqual(retry.vmID, first.vmID)
        XCTAssertTrue(LeaseReceipt.verify(retryReceipt))

        // First enforce transitions active -> draining
        let lowBattery = HostProtectionSnapshot(
            settings: AppSettings(pauseOnBattery: true, batteryPauseThreshold: 20),
            powerState: PowerState(isOnBattery: true, batteryLevel: 10)
        )
        let drainReceipts = try await leaseManager.enforceHostProtections(lowBattery, terminateDrainingImmediately: false)
        XCTAssertEqual(drainReceipts.count, 1)
        XCTAssertEqual(drainReceipts[0].payload.status, .draining)

        // Escalating with terminateDrainingImmediately: true terminates the already-draining lease
        let termReceipts = try await leaseManager.enforceHostProtections(lowBattery, terminateDrainingImmediately: true)
        XCTAssertEqual(termReceipts.count, 1)
        XCTAssertEqual(termReceipts[0].payload.status, .terminated)
        XCTAssertTrue(LeaseReceipt.verify(termReceipts[0]))
    }
}
