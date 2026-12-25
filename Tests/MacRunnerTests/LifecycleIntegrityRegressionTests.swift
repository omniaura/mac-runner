import Foundation
import XCTest
@testable import MacRunner

/// Regression tests for VM registry authority (2-VM cap, ownership) and lease terminal-state integrity.
final class LifecycleIntegrityRegressionTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!
    private var vmRoot: URL!
    private var registryURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        baseImageURL = tempDir.appendingPathComponent("base.img")
        try Data("macos-base".utf8).write(to: baseImageURL)
        vmRoot = tempDir.appendingPathComponent("vms", isDirectory: true)
        registryURL = vmRoot.appendingPathComponent("registry.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - VM registry

    func testStaleManagerCannotBootAnAlreadyRunningVMPastTheCap() async throws {
        let first = makeVMManager()
        let vm1 = try await first.createVM(profile: profile("cap-1"))
        let vm2 = try await first.createVM(profile: profile("cap-2"))
        let staleDriver = InMemoryVMDriver()
        let stale = makeVMManager(driver: staleDriver)

        _ = try await first.startVM(namedOrID: vm1.id.uuidString)
        await assertThrows("A second manager must not boot the same VM") {
            _ = try await stale.startVM(namedOrID: vm1.id.uuidString)
        }
        let duplicateBoots = await staleDriver.startHistory
        XCTAssertTrue(duplicateBoots.isEmpty)

        // The record still belongs to the first manager, and the real second slot stays usable.
        _ = try await first.startVM(namedOrID: vm2.id.uuidString)
        XCTAssertEqual(MacOSVMManager.readPersistedSlotSummary(registryURL: registryURL).activeSlots, 2)
    }

    func testStaleManagerCannotDestroyALiveVM() async throws {
        let owner = makeVMManager()
        let vm = try await owner.createVM(profile: profile("live"))
        let stale = makeVMManager()
        _ = try await owner.startVM(namedOrID: vm.id.uuidString)

        await assertThrows("destroyVM must consult the authoritative registry") {
            try await stale.destroyVM(namedOrID: vm.id.uuidString)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.workspaceDirectory))
        XCTAssertEqual(MacOSVMManager.readPersistedSlotSummary(registryURL: registryURL).activeSlots, 1)
    }

    func testManagerCannotDestroyALiveVMItNeverSaw() async throws {
        let blind = makeVMManager()
        let owner = makeVMManager()
        let vm = try await owner.createVM(profile: profile("unseen"))
        _ = try await owner.startVM(namedOrID: vm.id.uuidString)

        await assertThrows("destroy") { try await blind.destroyVM(namedOrID: vm.id.uuidString) }
        XCTAssertEqual(MacOSVMManager.readPersistedSlotSummary(registryURL: registryURL).activeSlots, 1)
        try await owner.destroyVM(namedOrID: vm.id.uuidString)
    }

    func testForeignLiveOwnerIsNeverReconciledStoppedOrDestroyed() async throws {
        let owner = makeVMManager()
        let vm = try await owner.createVM(profile: profile("foreign"))
        _ = try await owner.startVM(namedOrID: vm.id.uuidString)
        // PID 1 is always alive and is never this process.
        try rewriteRegistry { $0["ownerPID"] = 1 }

        let other = makeVMManager()
        let reconciled = await other.reconcileRunningState(for: vm.id)
        XCTAssertEqual(reconciled?.state, .running)
        await assertThrows("stop") { _ = try await other.stopVM(namedOrID: vm.id.uuidString) }
        await assertThrows("destroy") { try await other.destroyVM(namedOrID: vm.id.uuidString) }
        XCTAssertEqual(MacOSVMManager.readPersistedSlotSummary(registryURL: registryURL).activeSlots, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.workspaceDirectory))
    }

    func testSweepKeepsWorkspacesRegisteredByOtherManagers() async throws {
        let stale = makeVMManager()
        let other = makeVMManager()
        let vm = try await other.createVM(profile: profile("newer"))
        let orphan = vmRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)

        let removed = try await stale.sweepOrphanedWorkspaces()
        XCTAssertEqual(removed.map(\.lastPathComponent), [orphan.lastPathComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.workspaceDirectory))
    }

    func testCorruptRegistryFailsClosedInsteadOfForgettingActiveSlots() async throws {
        let manager = makeVMManager()
        let vm = try await manager.createVM(profile: profile("corrupt"))
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: registryURL)

        await assertThrows("start") { _ = try await manager.startVM(namedOrID: vm.id.uuidString) }
        XCTAssertEqual(MacOSVMManager.readPersistedSlotSummary(registryURL: registryURL).availableSlots, 0)
        await assertThrows("sweep") { _ = try await manager.sweepOrphanedWorkspaces() }
        let fresh = makeVMManager()
        let blocked = await fresh.slotSummary().availableSlots
        XCTAssertEqual(blocked, 0, "An unknown VM count must not look like free capacity")
        await assertThrows("create") { _ = try await fresh.createVM(profile: self.profile("corrupt-2")) }
        XCTAssertEqual(try Data(contentsOf: registryURL), garbage, "A registry we cannot read must not be overwritten")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.workspaceDirectory))

        try FileManager.default.removeItem(at: registryURL)
        let recovered = await fresh.slotSummary().availableSlots
        XCTAssertEqual(recovered, 2, "Slots must come back once the registry is readable")
    }

    // MARK: - Lease terminal states

    func testTerminalLeasesCannotBeRewrittenAsCompleted() async throws {
        let tamper = MockAntiTamperGuard(debuggerAttached: false)
        let leases = makeLeaseManager(driver: InMemoryVMDriver(), antiTamper: tamper)
        let (active, _) = try await leases.requestLease(leaseRequest("tampered"))
        XCTAssertEqual(active.status, .active, "\(active.rejectionReasons)")
        let (rejected, _) = try await leases.requestLease(
            leaseRequest("rejected"),
            protection: HostProtectionSnapshot(isManuallyPaused: true)
        )
        XCTAssertEqual(rejected.status, .rejected)
        tamper.setDebuggerAttached(true)
        let evicted = try await leases.verifyActiveLeasesIntegrity()
        XCTAssertEqual(evicted.map(\.payload.status), [.terminated])

        for (id, status) in [(rejected.leaseID, ComputeLeaseStatus.rejected), (active.leaseID, .terminated)] {
            await assertThrows("\(status) is final") {
                _ = try await leases.terminateLease(leaseID: id, completedNormally: true)
            }
            let final = await leases.lease(id: id)
            XCTAssertEqual(final?.status, status)
        }
    }

    func testEvictionDuringGracefulShutdownWinsOverCompletion() async throws {
        let tamper = MockAntiTamperGuard(debuggerAttached: false)
        let driver = GatedStopVMDriver()
        let leases = makeLeaseManager(driver: driver, antiTamper: tamper)
        let (lease, _) = try await leases.requestLease(leaseRequest("race"))
        XCTAssertEqual(lease.status, .active, "\(lease.rejectionReasons)")

        let graceful = Task { try await leases.terminateLease(leaseID: lease.leaseID, completedNormally: true) }
        await driver.waitUntilStopping()
        tamper.setDebuggerAttached(true)
        let eviction = Task { try await leases.verifyActiveLeasesIntegrity() }
        try await Task.sleep(for: .milliseconds(100))
        await driver.release()

        let completedReceipt = try? await graceful.value.receipt
        let evictionReceipts = (try? await eviction.value) ?? []
        let final = await leases.lease(id: lease.leaseID)
        XCTAssertEqual(final?.status, .terminated)
        XCTAssertEqual(final?.terminationReason, LeaseRejectionReason.antiTamperDebuggerDetected.rawValue)
        let statuses = ([completedReceipt].compactMap { $0 } + evictionReceipts).map(\.payload.status)
        XCTAssertFalse(statuses.contains(.completed), "No completed receipt may be signed for a tampered lease")
        XCTAssertTrue(statuses.contains(.terminated))
    }

    func testOneFailedTeardownDoesNotLeaveOtherLeasesRunning() async throws {
        let driver = GatedStopVMDriver()
        let leases = makeLeaseManager(driver: driver, antiTamper: MockAntiTamperGuard(debuggerAttached: false))
        for name in ["first", "second"] {
            let (lease, _) = try await leases.requestLease(leaseRequest(name))
            XCTAssertEqual(lease.status, .active, "\(lease.rejectionReasons)")
        }
        let paused = HostProtectionSnapshot(isManuallyPaused: true)
        await driver.failNextStop()
        await assertThrows("The failed teardown must be reported") {
            _ = try await leases.enforceHostProtections(paused, terminateDrainingImmediately: true)
        }
        let remaining = await leases.activeLeases()
        XCTAssertEqual(remaining.map(\.status), [.draining], "Only the failed teardown may be left")

        _ = try await leases.enforceHostProtections(paused, terminateDrainingImmediately: true)
        let afterRetry = await leases.activeLeases()
        XCTAssertTrue(afterRetry.isEmpty)
    }

    func testStaleSnapshotCannotClearManualPause() async throws {
        let leases = makeLeaseManager(driver: InMemoryVMDriver(), antiTamper: MockAntiTamperGuard(debuggerAttached: false))
        await leases.setManuallyPaused(true)
        let (paused, _) = try await leases.requestLease(leaseRequest("paused"), protection: HostProtectionSnapshot())
        XCTAssertEqual(paused.status, .rejected)
        XCTAssertTrue(paused.rejectionReasons.contains(.hostPaused))
        let status = try await leases.nodeStatus(protection: HostProtectionSnapshot())
        XCTAssertFalse(status.admittingLeases, "Status must agree with admission")
        XCTAssertTrue(status.blockedReasons.contains(.hostPaused))

        await leases.setManuallyPaused(false)
        let (resumed, _) = try await leases.requestLease(leaseRequest("resumed"), protection: HostProtectionSnapshot())
        XCTAssertEqual(resumed.status, .active, "\(resumed.rejectionReasons)")
    }

    // MARK: - Helpers

    private func makeVMManager(driver: any MacOSVMDriver = InMemoryVMDriver()) -> MacOSVMManager {
        MacOSVMManager(
            driver: driver,
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            registryURL: registryURL,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
    }

    private func makeLeaseManager(driver: any MacOSVMDriver, antiTamper: MockAntiTamperGuard) -> LeaseManager {
        LeaseManager(
            vmManager: makeVMManager(driver: driver),
            attestationService: HardwareAttestationService(
                storageDirectory: tempDir.appendingPathComponent("attest", isDirectory: true),
                forceSoftwareFallback: true
            ),
            securityTier: .tier2Confidential,
            antiTamper: antiTamper,
            postureProvider: { Self.healthyPosture() }
        )
    }

    private func profile(_ name: String, policy: VMSecurityPolicy = .strictMultiTenant) -> VMProfile {
        VMProfile(
            name: name,
            baseImagePath: baseImageURL.path,
            quota: VMQuota(vcpus: 2, memoryBytes: 4 * 1_073_741_824, diskBytes: 32 * 1_073_741_824),
            securityPolicy: policy
        )
    }

    private func leaseRequest(_ name: String) -> ComputeLeaseRequest {
        ComputeLeaseRequest(tenantID: "tenant-\(name)", vmProfile: profile(name, policy: .tier2Confidential))
    }

    private func rewriteRegistry(_ mutate: (inout [String: Any]) -> Void) throws {
        var records = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: registryURL)) as? [[String: Any]]
        )
        for index in records.indices { mutate(&records[index]) }
        try JSONSerialization.data(withJSONObject: records).write(to: registryURL)
    }

    private func assertThrows(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected an error: \(message)", file: file, line: line)
        } catch {}
    }

    private static func healthyPosture() -> HostSecurityPosture {
        HostSecurityPosture.build(
            sip: SIPStatus(isEnabled: true, rawConfig: 0, relaxedFlags: [], csrutilOutput: "enabled", source: "test"),
            ssv: SSVStatus(
                authenticatedRootEnabled: true,
                rootMountedFromSealedSnapshot: true,
                rootMountSource: "/dev/disk3s1s1",
                statusOutput: "enabled"
            ),
            bootSecurity: .fullSecurity,
            bootSecuritySource: "test",
            codeSignature: CodeSignaturePosture(
                isValid: true,
                isHardenedRuntime: true,
                hasGetTaskAllow: false,
                isAdHocSigned: false,
                teamIdentifier: "TEAMID1234",
                signingIdentifier: "com.ditto.mac-runner",
                binarySHA256: String(repeating: "a", count: 64),
                executablePath: "/usr/local/bin/mac-runner",
                validationError: nil
            ),
            debuggerAttached: false,
            denyAttachResult: .enforced,
            mdm: MDMPosture(
                isEnrolled: false,
                isADESupervised: false,
                attestationCertificateChainValid: false
            ),
            secureEnclaveAvailable: true,
            secureEnclaveKeyBacked: true
        )
    }
}

/// Holds the first graceful `stopVM` open until released; forced stops return immediately.
private actor GatedStopVMDriver: MacOSVMDriver {
    nonisolated let driverName = "gated-stop-test-driver"
    private var running: Set<UUID> = []
    private var stopping = false
    private var released = false
    private var failsNextStop = false

    nonisolated func checkHostSupport() throws {}

    func startVM(_ instance: VMInstance) async throws { running.insert(instance.id) }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        if failsNextStop {
            failsNextStop = false
            throw CocoaError(.userCancelled)
        }
        stopping = true
        while !force && !released { try await Task.sleep(for: .milliseconds(5)) }
        running.remove(id)
    }

    func isRunning(id: UUID) async -> Bool { running.contains(id) }
    func metrics(for id: UUID) async -> VMResourceMetrics? { nil }

    func waitUntilStopping() async {
        while !stopping { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func release() { released = true }
    func failNextStop() { failsNextStop = true }
}
