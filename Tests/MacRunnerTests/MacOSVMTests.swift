import Foundation
import XCTest
@testable import MacRunner

final class MacOSVMTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!
    private var auxTemplateURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-vm-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        baseImageURL = tempDir.appendingPathComponent("base-macos15.img")
        try Data("base-macos-disk-image-content".utf8).write(to: baseImageURL)

        auxTemplateURL = tempDir.appendingPathComponent("base-aux.img")
        try Data("nvram-template".utf8).write(to: auxTemplateURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeProfile(name: String, network: VMNetworkPolicy = .egressTunnelDefault) -> VMProfile {
        VMProfile(
            name: name,
            baseImagePath: baseImageURL.path,
            auxiliaryStorageTemplatePath: auxTemplateURL.path,
            quota: VMQuota(
                vcpus: 2,
                memoryBytes: 4 * 1_073_741_824,
                diskBytes: 32 * 1_073_741_824
            ),
            securityPolicy: VMSecurityPolicy(
                allowHostFolderMounts: false,
                allowClipboardSharing: false,
                wipeEphemeralDiskOnTeardown: true,
                networkPolicy: network
            ),
            enableParavirtualizedGPU: true,
            guestMacOSMajorVersion: 15
        )
    }

    func testEnforcesTwoConcurrentMacOSVMSlotCap() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms", isDirectory: true)
        let driver = InMemoryVMDriver()
        let manager = MacOSVMManager(
            driver: driver,
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )

        let vm1 = try await manager.createVM(profile: makeProfile(name: "tenant-1"))
        let vm2 = try await manager.createVM(profile: makeProfile(name: "tenant-2"))
        let vm3 = try await manager.createVM(profile: makeProfile(name: "tenant-3"))

        _ = try await manager.startVM(namedOrID: vm1.name)
        _ = try await manager.startVM(namedOrID: vm2.name)

        let slotsAtCap = await manager.slotSummary()
        XCTAssertEqual(slotsAtCap.activeSlots, 2)
        XCTAssertEqual(slotsAtCap.availableSlots, 0)
        XCTAssertEqual(slotsAtCap.maxSlots, 2)

        do {
            _ = try await manager.startVM(namedOrID: vm3.name)
            XCTFail("Expected 3rd concurrent macOS VM to fail with slotLimitReached")
        } catch let error as MacOSVMError {
            XCTAssertEqual(error, .slotLimitReached(active: 2, limit: 2))
        }

        // Stopping vm1 frees a slot so vm3 can boot
        _ = try await manager.stopVM(namedOrID: vm1.id.uuidString)
        let started3 = try await manager.startVM(namedOrID: vm3.name)
        XCTAssertEqual(started3.state, .running)

        let slotsAfter = await manager.slotSummary()
        XCTAssertEqual(slotsAfter.activeSlots, 2)
        XCTAssertEqual(slotsAfter.runningVMNames, ["tenant-2", "tenant-3"])
    }

    func testEphemeralAPFSCloneIsolationAndWipeOnDestroy() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms", isDirectory: true)
        let cloneManager = APFSCloneManager(rootDirectory: vmRoot)
        let manager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: cloneManager,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )

        let vm = try await manager.createVM(profile: makeProfile(name: "ephemeral-1"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.ephemeralDiskPath))
        XCTAssertNotNil(vm.auxiliaryStoragePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.auxiliaryStoragePath!))

        // Mutating the cloned ephemeral disk must not mutate the base image
        try Data("tenant-secret-data".utf8).write(to: URL(fileURLWithPath: vm.ephemeralDiskPath))
        let baseData = try Data(contentsOf: baseImageURL)
        XCTAssertEqual(String(decoding: baseData, as: UTF8.self), "base-macos-disk-image-content")

        // Start then destroy: workspace must be wiped cleanly
        _ = try await manager.startVM(namedOrID: vm.name)
        try await manager.destroyVM(namedOrID: vm.name)

        XCTAssertFalse(FileManager.default.fileExists(atPath: vm.workspaceDirectory))
        let remaining = await manager.listVMs()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testSparseCopyFallbackAndOrphanSweep() throws {
        let vmRoot = tempDir.appendingPathComponent("vms-fallback", isDirectory: true)
        let cloneManager = APFSCloneManager(rootDirectory: vmRoot)

        let keepID = UUID()
        let orphanID = UUID()

        let snap1 = try cloneManager.createEphemeralSnapshot(
            vmID: keepID,
            baseImageURL: baseImageURL,
            forceFallbackCopy: true
        )
        XCTAssertEqual(snap1.cloneMethod, .sparseCopyFallback)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snap1.diskImageURL.path))

        let snap2 = try cloneManager.createEphemeralSnapshot(
            vmID: orphanID,
            baseImageURL: baseImageURL
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: snap2.workspaceDirectory.path))

        let swept = try cloneManager.sweepOrphanedWorkspaces(keeping: [keepID])
        XCTAssertEqual(swept.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snap1.workspaceDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snap2.workspaceDirectory.path))

        // Path traversal / outside-root wipe must be refused
        let outsideDir = tempDir.appendingPathComponent("do-not-delete", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try cloneManager.wipeWorkspaceDirectory(outsideDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideDir.path))
    }

    func testRejectsUnsafeMultiTenantSecurityPoliciesAndBadQuotas() throws {
        var hostMountProfile = makeProfile(name: "bad-mount")
        hostMountProfile.securityPolicy.allowHostFolderMounts = true
        XCTAssertThrowsError(try hostMountProfile.validate(hostPhysicalCPUs: 16, hostMemoryBytes: 64 * 1_073_741_824)) { error in
            guard case MacOSVMError.securityPolicyViolation = error else {
                return XCTFail("Expected securityPolicyViolation, got \(error)")
            }
        }

        var clipboardProfile = makeProfile(name: "bad-clip")
        clipboardProfile.securityPolicy.allowClipboardSharing = true
        XCTAssertThrowsError(try clipboardProfile.validate(hostPhysicalCPUs: 16, hostMemoryBytes: 64 * 1_073_741_824))

        var oldGuestProfile = makeProfile(name: "old-guest")
        oldGuestProfile.guestMacOSMajorVersion = 13
        XCTAssertThrowsError(try oldGuestProfile.validate(hostPhysicalCPUs: 16, hostMemoryBytes: 64 * 1_073_741_824)) { error in
            guard case MacOSVMError.unsupportedGuestOS = error else {
                return XCTFail("Expected unsupportedGuestOS, got \(error)")
            }
        }

        var hugeQuotaProfile = makeProfile(name: "huge-quota")
        hugeQuotaProfile.quota.vcpus = 128
        XCTAssertThrowsError(try hugeQuotaProfile.validate(hostPhysicalCPUs: 16, hostMemoryBytes: 64 * 1_073_741_824)) { error in
            guard case MacOSVMError.invalidQuota = error else {
                return XCTFail("Expected invalidQuota, got \(error)")
            }
        }
    }

    func testPersistedSlotSummaryReadsRegistry() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-persist", isDirectory: true)
        let registryURL = vmRoot.appendingPathComponent("registry.json")
        let manager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            registryURL: registryURL,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )

        let vm = try await manager.createVM(profile: makeProfile(name: "persisted-vm"))
        _ = try await manager.startVM(namedOrID: vm.name)

        let summary = MacOSVMManager.readPersistedSlotSummary(registryURL: registryURL)
        XCTAssertEqual(summary.activeSlots, 1)
        XCTAssertEqual(summary.availableSlots, 1)
        XCTAssertEqual(summary.totalVMs, 1)
        XCTAssertEqual(summary.runningVMNames, ["persisted-vm"])
    }

    func testMissingAuxiliaryStorageTemplateFailsCreate() async {
        let vmRoot = tempDir.appendingPathComponent("vms-missing-aux", isDirectory: true)
        let manager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        var profile = makeProfile(name: "missing-aux")
        profile.auxiliaryStorageTemplatePath = tempDir.appendingPathComponent("does-not-exist.img").path

        do {
            _ = try await manager.createVM(profile: profile)
            XCTFail("Expected invalidProfile for missing auxiliary storage template")
        } catch let error as MacOSVMError {
            guard case .invalidProfile = error else {
                return XCTFail("Expected invalidProfile, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
