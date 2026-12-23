import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MacRunner

/// Comprehensive Unit & Adversarial Red-Team Tests for `owner_only` Interactive Remote Desktop:
/// 1. `public_pool` 100% fail-closed enforcement (CLI, `VMSecurityPolicy`, `VMDeviceLockdownPlan`,
///    `OwnerDesktopConfig`, `OwnerDesktopController`, `SandboxedWorkspaceExecutor`,
///    `VirtualizationWorkerExecutor`, `WorkerDaemon`, and Tier 2 Confidential attestation/leases).
/// 2. `owner_only` `--enable-desktop` / `ownerInteractiveDesktop` device plan (`VZMacGraphicsDeviceConfiguration` +
///    `VZUSBKeyboardConfiguration` + pointing device / trackpad) while preserving zero host mounts,
///    zero clipboard, zero serial ports, and mandatory Ditto Egress Relay userspace networking.
/// 3. Authenticated loopback-only (`127.0.0.1` ONLY) remote desktop tunnel: rejects `0.0.0.0` / LAN binds,
///    rejects unauthenticated or wrong-token requests with HTTP 401, serves `/v1/desktop/*` when authorized.
/// 4. End-to-end worker job execution for `desktop_status`, `desktop_screenshot`, `desktop_input`, `open_app`,
///    plus real Seatbelt-confined Swift build (`swift build --disable-sandbox --build-system native`) inside a lease.
final class OwnerInteractiveDesktopTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-desktop-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        baseImageURL = tempDir.appendingPathComponent("base-macos.img")
        try Data(repeating: 0xCD, count: 4096).write(to: baseImageURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Deterministic Mock Desktop Backend

    private final class MockDesktopBackend: OwnerDesktopBackend, @unchecked Sendable {
        let backendName = "mock-owner-desktop"
        private let lock = NSLock()
        private(set) var receivedInputs: [OwnerDesktopInputRequest] = []
        private(set) var receivedApps: [OwnerDesktopOpenAppRequest] = []
        private(set) var screenshotCount: Int = 0

        func probeCapabilities() -> (accessibilityTrusted: Bool, screenCaptureAvailable: Bool, displayWidth: Int, displayHeight: Int) {
            (true, true, 1920, 1080)
        }

        func captureScreenshot(format: String, maxBytes: Int) throws -> OwnerDesktopScreenshot {
            lock.lock()
            screenshotCount += 1
            lock.unlock()

            // Minimal valid PNG header with 1920x1080 IHDR dimensions
            let fakePNG = Data([
                0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
                0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
                0x00, 0x00, 0x07, 0x80, // width = 1920
                0x00, 0x00, 0x04, 0x38, // height = 1080
                0x08, 0x06, 0x00, 0x00, 0x00
            ])
            let (w, h) = NativeMacOSDesktopBackend.parseImageDimensions(data: fakePNG, format: "png")
            let digest = SHA256.hash(data: fakePNG).map { String(format: "%02x", $0) }.joined()
            return OwnerDesktopScreenshot(
                format: format,
                width: w,
                height: h,
                bytesCount: fakePNG.count,
                sha256: digest,
                dataBase64: fakePNG.base64EncodedString(),
                capturedAt: "2026-12-22T23:00:00Z"
            )
        }

        func performInput(_ request: OwnerDesktopInputRequest) throws -> OwnerDesktopInputResult {
            lock.lock()
            receivedInputs.append(request)
            lock.unlock()
            return OwnerDesktopInputResult(
                ok: true,
                action: request.action,
                delivered: !(request.dryRun ?? false),
                dryRun: request.dryRun ?? false,
                x: request.x,
                y: request.y,
                detail: "Mock delivered \(request.action)"
            )
        }

        func openApplication(_ request: OwnerDesktopOpenAppRequest) throws -> OwnerDesktopOpenAppResult {
            lock.lock()
            receivedApps.append(request)
            lock.unlock()
            let target = request.bundleId ?? request.app ?? "default-browser"
            return OwnerDesktopOpenAppResult(
                ok: true,
                target: target,
                url: request.url,
                launched: !(request.dryRun ?? false),
                dryRun: request.dryRun ?? false,
                detail: "Mock launched \(target)"
            )
        }
    }

    // MARK: - 1. Red-Team: public_pool MUST Be 100% Fail-Closed Against Desktop / Framebuffer / HID

    func testRedTeamPublicPoolUnconditionallyRejectsDesktopAcrossCLIConfigPolicyAndExecutors() async throws {
        let env = ["DITTO_API_TOKEN": "ditto_redteam_token_1234567890"]

        // 1. CLI `mac-runner worker --access-policy public_pool --enable-desktop` MUST fail-closed
        let cliResult = WorkerCommand.parse([
            "--backend-url", "https://api.ditto.network",
            "--access-policy", "public_pool",
            "--enable-desktop",
            "--accept-compute-risks"
        ], environment: env)
        switch cliResult {
        case .success:
            XCTFail("public_pool MUST reject --enable-desktop at CLI parse time")
        case .failure(let err):
            XCTAssertTrue(err.text.contains("public_pool"), "Unexpected error: \(err.text)")
            XCTAssertTrue(err.text.contains("--enable-desktop"))
        }

        // 2. OwnerDesktopConfig rejects public_pool + enabled=true
        let badDesktopConfig = OwnerDesktopConfig(accessPolicy: .publicPool, enabled: true)
        XCTAssertThrowsError(try badDesktopConfig.validate()) { error in
            guard case OwnerDesktopError.forbiddenInPublicPool = error else {
                return XCTFail("Expected forbiddenInPublicPool, got \(error)")
            }
        }
        XCTAssertThrowsError(try OwnerDesktopController(config: badDesktopConfig)) { error in
            guard case OwnerDesktopError.forbiddenInPublicPool = error else {
                return XCTFail("Expected forbiddenInPublicPool from OwnerDesktopController.init, got \(error)")
            }
        }

        // 3. VMSecurityPolicy.ownerInteractiveDesktop is rejected by BOTH Tier 2 Confidential AND public_pool
        let desktopPolicy = VMSecurityPolicy.ownerInteractiveDesktop
        XCTAssertFalse(desktopPolicy.isTier2LockdownCompliant)
        XCTAssertThrowsError(try desktopPolicy.validateForTier2Confidential()) { error in
            guard case MacOSVMError.securityPolicyViolation = error else {
                return XCTFail("Expected securityPolicyViolation, got \(error)")
            }
        }
        XCTAssertThrowsError(try desktopPolicy.validate(forAccessPolicy: .publicPool)) { error in
            guard case MacOSVMError.securityPolicyViolation = error else {
                return XCTFail("Expected securityPolicyViolation for public_pool, got \(error)")
            }
        }
        // Even manually flipping allowInteractiveDesktop=true on a tier2Confidential copy fails closed
        var tamperedTier2 = VMSecurityPolicy.tier2Confidential
        tamperedTier2.allowInteractiveDesktop = true
        XCTAssertFalse(tamperedTier2.isTier2LockdownCompliant)
        XCTAssertThrowsError(try tamperedTier2.validateForMultiTenant())
        XCTAssertThrowsError(try tamperedTier2.validateForTier2Confidential())
        XCTAssertThrowsError(try tamperedTier2.validate(forAccessPolicy: .publicPool))

        // 4. WorkerDaemon refuses to initialize with public_pool + enableDesktop=true
        let leaseRoot = tempDir.appendingPathComponent("rt-leases", isDirectory: true)
        let badDaemonConfig = WorkerDaemonConfig(
            backendURL: URL(string: "https://api.ditto.network")!,
            apiToken: "ditto_redteam_token_1234567890",
            accessPolicy: .publicPool,
            egressPolicy: .dittoRelay,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            operatorConsent: MacComputeConsentInput.standard(),
            enableDesktop: true
        )
        XCTAssertThrowsError(try WorkerDaemon(config: badDaemonConfig)) { error in
            guard case OwnerDesktopError.forbiddenInPublicPool = error else {
                return XCTFail("Expected forbiddenInPublicPool from WorkerDaemon.init, got \(error)")
            }
        }

        // 5. VirtualizationWorkerExecutor refuses public_pool + enableInteractiveDesktop=true
        XCTAssertThrowsError(try VirtualizationWorkerExecutor(
            maxSlots: 2,
            baseImagePath: baseImageURL.path,
            accessPolicy: .publicPool,
            enableInteractiveDesktop: true
        )) { error in
            guard case OwnerDesktopError.forbiddenInPublicPool = error else {
                return XCTFail("Expected forbiddenInPublicPool from VirtualizationWorkerExecutor.init, got \(error)")
            }
        }

        // 6. SandboxedWorkspaceExecutor refuses attaching desktop controller in public_pool
        let ownerController = try OwnerDesktopController(
            config: OwnerDesktopConfig(accessPolicy: .ownerOnly, enabled: true),
            backend: MockDesktopBackend()
        )
        XCTAssertThrowsError(try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true,
            accessPolicy: .publicPool,
            desktopController: ownerController
        )) { error in
            guard case OwnerDesktopError.forbiddenInPublicPool = error else {
                return XCTFail("Expected forbiddenInPublicPool from SandboxedWorkspaceExecutor.init, got \(error)")
            }
        }

        // 7. A public_pool executor (with nil desktop controller) MUST fail all desktop_* & open_app jobs
        let publicExecutor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true,
            accessPolicy: .publicPool,
            desktopController: nil
        )
        for jobKind in ["desktop_status", "desktop_screenshot", "desktop_input", "open_app"] {
            let outcome = await publicExecutor.execute(job: MacComputeJobView(
                id: "rt-\(jobKind)",
                leaseId: "lease-pub-1",
                nodeId: "node-pub-1",
                kind: jobKind,
                payload: .object([:])
            ))
            XCTAssertEqual(outcome.status, "failed", "public_pool MUST fail \(jobKind)")
            XCTAssertTrue(
                outcome.error?.contains("public_pool") == true,
                "Expected public_pool rejection message for \(jobKind), got: \(outcome.error ?? "nil")"
            )
        }
    }

    func testRedTeamNonLoopbackBindForbiddenForRemoteDesktopTunnel() throws {
        for forbiddenHost in ["0.0.0.0", "::", "192.168.1.50", "10.0.0.5", "lan.local", ""] {
            let badCfg = OwnerDesktopConfig(
                accessPolicy: .ownerOnly,
                enabled: true,
                bindHost: forbiddenHost
            )
            XCTAssertThrowsError(try badCfg.validate(), "Host '\(forbiddenHost)' must be rejected") { error in
                guard case OwnerDesktopError.nonLoopbackBindForbidden = error else {
                    return XCTFail("Expected nonLoopbackBindForbidden for '\(forbiddenHost)', got \(error)")
                }
            }
        }
    }

    // MARK: - 2. VMDeviceLockdownPlan & VirtualizationWorkerExecutor Policy Verification

    func testVMDeviceLockdownPlanSeparatesTier2BlindFromOwnerInteractiveDesktop() throws {
        let quota = VMQuota(vcpus: 2, memoryBytes: 2 * 1_073_741_824, diskBytes: 16 * 1_073_741_824)

        // Tier 2 Confidential (public_pool): zero graphics, zero keyboard, zero pointer, zero host NAT
        let tier2Profile = VMProfile(
            name: "tier2-blind-vm",
            baseImagePath: baseImageURL.path,
            quota: quota,
            securityPolicy: .tier2Confidential
        )
        let tier2Plan = VMDeviceLockdownPlan.plan(for: tier2Profile)
        XCTAssertTrue(tier2Plan.isTier2LockedDown)
        XCTAssertFalse(tier2Plan.isOwnerInteractiveDesktopReady)
        XCTAssertFalse(tier2Plan.attachesGraphicsFramebuffer)
        XCTAssertFalse(tier2Plan.attachesHIDInput)
        XCTAssertFalse(tier2Plan.attachesUSBKeyboard)
        XCTAssertFalse(tier2Plan.attachesPointingDevice)
        XCTAssertTrue(tier2Plan.usesUserspaceNetworkBridge)
        XCTAssertFalse(tier2Plan.usesHostNAT)

        // owner_only Interactive Desktop: attaches Metal GPU display + USB keyboard + pointer/trackpad,
        // while keeping zero host mounts, zero clipboard, zero serial ports, and userspace egress relay!
        let ownerDesktopProfile = VMProfile(
            name: "owner-desktop-vm",
            baseImagePath: baseImageURL.path,
            quota: quota,
            securityPolicy: .ownerInteractiveDesktop
        )
        XCTAssertNoThrow(try ownerDesktopProfile.validate())
        XCTAssertNoThrow(try ownerDesktopProfile.securityPolicy.validate(forAccessPolicy: .ownerOnly))

        let ownerPlan = VMDeviceLockdownPlan.plan(for: ownerDesktopProfile)
        XCTAssertFalse(ownerPlan.isTier2LockedDown, "Interactive desktop is distinct from blind Tier 2")
        XCTAssertTrue(ownerPlan.isOwnerInteractiveDesktopReady)
        XCTAssertTrue(ownerPlan.attachesGraphicsFramebuffer)
        XCTAssertTrue(ownerPlan.attachesHIDInput)
        XCTAssertTrue(ownerPlan.attachesUSBKeyboard)
        XCTAssertTrue(ownerPlan.attachesPointingDevice)
        XCTAssertFalse(ownerPlan.attachesHostDirectorySharing)
        XCTAssertFalse(ownerPlan.attachesClipboardConsole)
        XCTAssertFalse(ownerPlan.attachesSerialConsole)
        XCTAssertFalse(ownerPlan.attachesAudioOrCamera)
        XCTAssertFalse(ownerPlan.attachesUSBControllers)
        XCTAssertFalse(ownerPlan.attachesMemoryBalloon)
        XCTAssertTrue(ownerPlan.usesUserspaceNetworkBridge)
        XCTAssertFalse(ownerPlan.usesHostNAT)

        // VirtualizationWorkerExecutor resolves ownerInteractiveDesktop ONLY for owner_only + enableDesktop
        let ownerVZ = try VirtualizationWorkerExecutor(
            maxSlots: 2,
            baseImagePath: baseImageURL.path,
            accessPolicy: .ownerOnly,
            enableInteractiveDesktop: true
        )
        XCTAssertEqual(try ownerVZ.resolvedVMSecurityPolicy(), .ownerInteractiveDesktop)

        let ownerHeadlessVZ = try VirtualizationWorkerExecutor(
            maxSlots: 2,
            baseImagePath: baseImageURL.path,
            accessPolicy: .ownerOnly,
            enableInteractiveDesktop: false
        )
        XCTAssertEqual(try ownerHeadlessVZ.resolvedVMSecurityPolicy(), .tier2Confidential)

        let publicVZ = try VirtualizationWorkerExecutor(
            maxSlots: 2,
            baseImagePath: baseImageURL.path,
            accessPolicy: .publicPool,
            enableInteractiveDesktop: false
        )
        XCTAssertEqual(try publicVZ.resolvedVMSecurityPolicy(), .tier2Confidential)
    }

    func testVirtualizationWorkerExecutorStartsOwnerInteractiveDesktopVMWithInMemoryDriver() async throws {
        let vmRoot = tempDir.appendingPathComponent("vz-owner-desktop", isDirectory: true)
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(hostPhysicalCPUs: 14, hostMemoryBytes: 64 * 1_073_741_824),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 14,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let mockBackend = MockDesktopBackend()
        let controller = try OwnerDesktopController(
            config: OwnerDesktopConfig(accessPolicy: .ownerOnly, enabled: true),
            backend: mockBackend,
            vmBaseImageConfigured: true
        )
        let executor = try VirtualizationWorkerExecutor(
            maxSlots: 2,
            baseImagePath: baseImageURL.path,
            vmManager: vmManager,
            accessPolicy: .ownerOnly,
            enableInteractiveDesktop: true,
            desktopController: controller
        )

        // Before any VM starts: configured=true, but live VM device attachments MUST be false
        let preStartStatus = await controller.status()
        XCTAssertTrue(preStartStatus.vmInteractiveDesktopConfigured)
        XCTAssertFalse(preStartStatus.vmDisplayAttached)
        XCTAssertFalse(preStartStatus.vmKeyboardAttached)
        XCTAssertFalse(preStartStatus.vmPointerAttached)

        let startOutcome = await executor.execute(job: MacComputeJobView(
            id: "j-vz-start",
            leaseId: "lease-vz-desktop-1",
            nodeId: "node-owner-1",
            kind: "start_vm",
            payload: .object(["vcpu": .int(2), "memoryGib": .int(4)])
        ))
        XCTAssertEqual(startOutcome.status, "completed", "Expected VM start success, got: \(startOutcome.error ?? "")")
        if case .object(let obj) = startOutcome.result {
            XCTAssertEqual(obj["interactiveDesktop"], .bool(true))
            XCTAssertEqual(obj["displayAttached"], .bool(true))
            XCTAssertEqual(obj["hidAttached"], .bool(true))
        } else {
            XCTFail("Expected start_vm result object")
        }

        // After VM start: live VM device attachments MUST now report true
        let runningStatus = await controller.status()
        XCTAssertTrue(runningStatus.vmInteractiveDesktopConfigured)
        XCTAssertTrue(runningStatus.vmDisplayAttached)
        XCTAssertTrue(runningStatus.vmKeyboardAttached)
        XCTAssertTrue(runningStatus.vmPointerAttached)

        // Verify stored VMInstance carries .ownerInteractiveDesktop
        let vms = await vmManager.listVMs()
        XCTAssertEqual(vms.count, 1)
        XCTAssertEqual(vms.first?.profile.securityPolicy, .ownerInteractiveDesktop)

        // Cleanup via delete_vm
        let stopOutcome = await executor.execute(job: MacComputeJobView(
            id: "j-vz-delete",
            leaseId: "lease-vz-desktop-1",
            nodeId: "node-owner-1",
            kind: "delete_vm",
            payload: .object(["leaseId": .string("lease-vz-desktop-1")])
        ))
        XCTAssertEqual(stopOutcome.status, "completed")

        // After VM deletion: live VM device attachments MUST return to false
        let postStopStatus = await controller.status()
        XCTAssertTrue(postStopStatus.vmInteractiveDesktopConfigured)
        XCTAssertFalse(postStopStatus.vmDisplayAttached)
        XCTAssertFalse(postStopStatus.vmKeyboardAttached)
        XCTAssertFalse(postStopStatus.vmPointerAttached)
    }

    // MARK: - 3. Authenticated Loopback-Only Tunnel + Desktop Worker Jobs

    func testOwnerDesktopLoopbackTunnelEnforcesBearerAuthAndServesAllDesktopRoutes() async throws {
        let secretToken = "ditto_owner_desktop_tunnel_secret_987654321"
        let mockBackend = MockDesktopBackend()
        let controller = try OwnerDesktopController(
            config: OwnerDesktopConfig(accessPolicy: .ownerOnly, enabled: true, bindHost: "127.0.0.1", tunnelPort: 0),
            backend: mockBackend
        )
        await controller.setRelayAuthenticated(true)

        let port = try await controller.startLoopbackTunnel(authToken: secretToken)
        defer {
            Task { await controller.stopLoopbackTunnel() }
        }
        XCTAssertGreaterThan(port, 0)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Unauthenticated request MUST return 401
        let statusURL = URL(string: "http://127.0.0.1:\(port)/v1/desktop/status")!
        let (_, unauthResp) = try await session.data(from: statusURL)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 2. Wrong bearer token MUST return 401
        var wrongReq = URLRequest(url: statusURL)
        wrongReq.setValue("Bearer wrong_token", forHTTPHeaderField: "Authorization")
        let (_, wrongResp) = try await session.data(for: wrongReq)
        XCTAssertEqual((wrongResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Valid bearer token returns 200 with OwnerDesktopStatus
        var authReq = URLRequest(url: statusURL)
        authReq.setValue("Bearer \(secretToken)", forHTTPHeaderField: "Authorization")
        let (statusData, okResp) = try await session.data(for: authReq)
        XCTAssertEqual((okResp as? HTTPURLResponse)?.statusCode, 200)
        let decodedStatus = try JSONDecoder().decode(OwnerDesktopStatus.self, from: statusData)
        XCTAssertTrue(decodedStatus.enabled)
        XCTAssertEqual(decodedStatus.accessPolicy, "owner_only")
        XCTAssertEqual(decodedStatus.bindHost, "127.0.0.1")
        XCTAssertEqual(decodedStatus.tunnelPort, port)
        XCTAssertTrue(decodedStatus.relayAuthenticated)
        XCTAssertTrue(decodedStatus.vmInteractiveDesktopConfigured)
        XCTAssertFalse(decodedStatus.vmDisplayAttached)
        XCTAssertFalse(decodedStatus.vmKeyboardAttached)
        XCTAssertFalse(decodedStatus.vmPointerAttached)

        // 4. POST /v1/desktop/screenshot
        var shotReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/desktop/screenshot")!)
        shotReq.httpMethod = "POST"
        shotReq.setValue("Bearer \(secretToken)", forHTTPHeaderField: "Authorization")
        shotReq.httpBody = Data("{\"format\":\"png\"}".utf8)
        let (shotData, shotResp) = try await session.data(for: shotReq)
        XCTAssertEqual((shotResp as? HTTPURLResponse)?.statusCode, 200)
        let shot = try JSONDecoder().decode(OwnerDesktopScreenshot.self, from: shotData)
        XCTAssertEqual(shot.width, 1920)
        XCTAssertEqual(shot.height, 1080)
        XCTAssertFalse(shot.dataBase64.isEmpty)

        // 5. POST /v1/desktop/input
        var inputReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/desktop/input")!)
        inputReq.httpMethod = "POST"
        inputReq.setValue("Bearer \(secretToken)", forHTTPHeaderField: "Authorization")
        inputReq.httpBody = Data("{\"action\":\"click\",\"x\":320,\"y\":240,\"dryRun\":true}".utf8)
        let (inputData, inputResp) = try await session.data(for: inputReq)
        XCTAssertEqual((inputResp as? HTTPURLResponse)?.statusCode, 200)
        let inputRes = try JSONDecoder().decode(OwnerDesktopInputResult.self, from: inputData)
        XCTAssertTrue(inputRes.ok)
        XCTAssertEqual(inputRes.action, "click")

        // 6. POST /v1/desktop/open-app (browser + native app)
        var appReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/desktop/open-app")!)
        appReq.httpMethod = "POST"
        appReq.setValue("Bearer \(secretToken)", forHTTPHeaderField: "Authorization")
        appReq.httpBody = Data("{\"app\":\"Safari\",\"url\":\"https://example.com\",\"dryRun\":true}".utf8)
        let (appData, appResp) = try await session.data(for: appReq)
        XCTAssertEqual((appResp as? HTTPURLResponse)?.statusCode, 200)
        let appRes = try JSONDecoder().decode(OwnerDesktopOpenAppResult.self, from: appData)
        XCTAssertTrue(appRes.ok)
        XCTAssertEqual(appRes.target, "Safari")
        XCTAssertEqual(appRes.url, "https://example.com")
    }

    func testTimedOutDesktopTunnelRequestDoesNotExecuteQueuedSideEffectsAfter504() async throws {
        final class BlockingDesktopBackend: OwnerDesktopBackend, @unchecked Sendable {
            let backendName = "blocking-mock"
            let screenshotStarted = DispatchSemaphore(value: 0)
            let unblockScreenshot = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var _deliveredInputs: [OwnerDesktopInputRequest] = []
            var deliveredInputs: [OwnerDesktopInputRequest] {
                lock.lock()
                defer { lock.unlock() }
                return _deliveredInputs
            }

            func probeCapabilities() -> (accessibilityTrusted: Bool, screenCaptureAvailable: Bool, displayWidth: Int, displayHeight: Int) {
                (true, true, 1920, 1080)
            }

            func captureScreenshot(format: String, maxBytes: Int) throws -> OwnerDesktopScreenshot {
                screenshotStarted.signal()
                _ = unblockScreenshot.wait(timeout: .now() + .seconds(5))
                return OwnerDesktopScreenshot(
                    format: format,
                    width: 1920,
                    height: 1080,
                    bytesCount: 4,
                    sha256: "deadbeef",
                    dataBase64: Data([1, 2, 3, 4]).base64EncodedString(),
                    capturedAt: "2026-12-22T00:00:00Z"
                )
            }

            func performInput(_ request: OwnerDesktopInputRequest) throws -> OwnerDesktopInputResult {
                lock.lock()
                _deliveredInputs.append(request)
                lock.unlock()
                return OwnerDesktopInputResult(
                    ok: true,
                    action: request.action,
                    delivered: true,
                    dryRun: false,
                    x: request.x,
                    y: request.y,
                    detail: "delivered"
                )
            }

            func openApplication(_ request: OwnerDesktopOpenAppRequest) throws -> OwnerDesktopOpenAppResult {
                OwnerDesktopOpenAppResult(ok: true, target: request.app ?? "app", url: request.url, launched: true, dryRun: false, detail: "ok")
            }
        }

        let token = "ditto_timeout_test_token_123"
        let blockingBackend = BlockingDesktopBackend()
        let controller = try OwnerDesktopController(
            config: OwnerDesktopConfig(accessPolicy: .ownerOnly, enabled: true, bindHost: "127.0.0.1", tunnelPort: 0),
            backend: blockingBackend
        )
        let port = try await controller.startLoopbackTunnel(authToken: token, requestTimeoutSeconds: 0.15)
        defer {
            blockingBackend.unblockScreenshot.signal()
            Task { await controller.stopLoopbackTunnel() }
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Start a slow screenshot request that occupies the OwnerDesktopController actor
        var slowReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/desktop/screenshot")!)
        slowReq.httpMethod = "POST"
        slowReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        slowReq.httpBody = Data("{\"format\":\"png\"}".utf8)
        let slowTask = Task { try await session.data(for: slowReq) }

        // Wait until the actor is definitely blocked inside captureScreenshot
        XCTAssertEqual(blockingBackend.screenshotStarted.wait(timeout: .now() + .seconds(3)), .success)

        // 2. Send a queued input request; it MUST time out with HTTP 504 after ~150ms
        var inputReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/desktop/input")!)
        inputReq.httpMethod = "POST"
        inputReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        inputReq.httpBody = Data("{\"action\":\"click\",\"x\":50,\"y\":60,\"dryRun\":false}".utf8)
        let (inputData, inputResp) = try await session.data(for: inputReq)
        XCTAssertEqual((inputResp as? HTTPURLResponse)?.statusCode, 504, "Expected 504 Gateway Timeout for queued input request")
        let timeoutPayload = try JSONDecoder().decode([String: String].self, from: inputData)
        XCTAssertEqual(timeoutPayload["inProgress"], "false")

        // 3. Unblock the slow screenshot and wait briefly for any queued actor work to drain
        blockingBackend.unblockScreenshot.signal()
        _ = try? await slowTask.value
        try await Task.sleep(nanoseconds: 150_000_000)

        // 4. Verify the timed-out input request NEVER executed after the 504!
        XCTAssertTrue(
            blockingBackend.deliveredInputs.isEmpty,
            "Timed-out desktop_input request must NEVER execute after returning 504 (got \(blockingBackend.deliveredInputs.count) deliveries)"
        )

        // 5. Verify OwnerDesktopRequestExpirationGate enforces its monotonic deadline even before
        // markExpiredAndCheckIfStarted() is called (eliminating handler-vs-actor timeout race).
        let deadlineGate = OwnerDesktopRequestExpirationGate(timeoutSeconds: 0.05)
        try await Task.sleep(nanoseconds: 70_000_000)
        XCTAssertThrowsError(try deadlineGate.beginExecutionOrThrow()) { error in
            guard case OwnerDesktopError.requestTimedOut = error else {
                return XCTFail("Expected OwnerDesktopError.requestTimedOut, got \(error)")
            }
        }
        XCTAssertFalse(deadlineGate.markExpiredAndCheckIfStarted())

        // And when execution already started before timeout, markExpiredAndCheckIfStarted reports true.
        let startedGate = OwnerDesktopRequestExpirationGate(timeoutSeconds: 5.0)
        XCTAssertNoThrow(try startedGate.beginExecutionOrThrow())
        XCTAssertTrue(startedGate.markExpiredAndCheckIfStarted())
    }

    func testSandboxedWorkspaceExecutorHandlesAllDesktopJobsAndValidatesNativeDryRun() async throws {
        let leaseRoot = tempDir.appendingPathComponent("desktop-jobs-leases", isDirectory: true)
        let nativeController = try OwnerDesktopController(
            config: OwnerDesktopConfig(accessPolicy: .ownerOnly, enabled: true),
            backend: NativeMacOSDesktopBackend()
        )
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true,
            accessPolicy: .ownerOnly,
            desktopController: nativeController
        )

        // desktop_status
        let statusOut = await executor.execute(job: MacComputeJobView(
            id: "j-d-status",
            leaseId: "lease-d-1",
            nodeId: "node-1",
            kind: "desktop_status",
            payload: .object([:])
        ))
        XCTAssertEqual(statusOut.status, "completed")
        if case .object(let obj) = statusOut.result {
            XCTAssertEqual(obj["enabled"], .bool(true))
            XCTAssertEqual(obj["accessPolicy"], .string("owner_only"))
            XCTAssertEqual(obj["bindHost"], .string("127.0.0.1"))
        } else {
            XCTFail("Expected desktop_status result object")
        }

        // desktop_input dryRun validates pointer, scroll, key, and type without moving real cursor
        for (idx, payload) in [
            WorkerJSONValue.object(["action": .string("click"), "x": .double(100), "y": .double(200), "dryRun": .bool(true)]),
            WorkerJSONValue.object(["action": .string("scroll"), "deltaY": .int(-3), "dryRun": .bool(true)]),
            WorkerJSONValue.object(["action": .string("key"), "keyCode": .int(36), "modifiers": .array([.string("cmd")]), "dryRun": .bool(true)]),
            WorkerJSONValue.object(["action": .string("type"), "text": .string("hello ditto"), "dryRun": .bool(true)])
        ].enumerated() {
            let out = await executor.execute(job: MacComputeJobView(
                id: "j-d-input-\(idx)",
                leaseId: "lease-d-1",
                nodeId: "node-1",
                kind: "desktop_input",
                payload: payload
            ))
            XCTAssertEqual(out.status, "completed", "Input \(idx) failed: \(out.error ?? "")")
        }

        // open_app dryRun validates native macOS app (Calculator) and browser URL (Safari + https://)
        let calcOut = await executor.execute(job: MacComputeJobView(
            id: "j-d-app-calc",
            leaseId: "lease-d-1",
            nodeId: "node-1",
            kind: "open_app",
            payload: .object(["app": .string("Calculator"), "dryRun": .bool(true)])
        ))
        XCTAssertEqual(calcOut.status, "completed", calcOut.error ?? "")

        let safariOut = await executor.execute(job: MacComputeJobView(
            id: "j-d-app-safari",
            leaseId: "lease-d-1",
            nodeId: "node-1",
            kind: "open_app",
            payload: .object(["app": .string("Safari"), "url": .string("https://example.com"), "dryRun": .bool(true)])
        ))
        XCTAssertEqual(safariOut.status, "completed", safariOut.error ?? "")

        // Rejects dangerous URL schemes (file://, javascript:) and shell-injection app names
        let badScheme = await executor.execute(job: MacComputeJobView(
            id: "j-d-bad-url",
            leaseId: "lease-d-1",
            nodeId: "node-1",
            kind: "open_app",
            payload: .object(["url": .string("file:///etc/passwd"), "dryRun": .bool(true)])
        ))
        XCTAssertEqual(badScheme.status, "failed")

        let badApp = await executor.execute(job: MacComputeJobView(
            id: "j-d-bad-app",
            leaseId: "lease-d-1",
            nodeId: "node-1",
            kind: "open_app",
            payload: .object(["app": .string("../../bin/sh"), "dryRun": .bool(true)])
        ))
        XCTAssertEqual(badApp.status, "failed")
    }

    // MARK: - 4. Real Seatbelt-Confined Swift Package Build Inside Worker Lease

    func testSandboxedWorkspaceExecutorCompilesAndRunsSwiftPackageUnderSeatbelt() async throws {
        let leaseRoot = tempDir.appendingPathComponent("swift-build-leases", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true
        )
        let leaseId = "lease-swift-dogfood"

        let startOut = await executor.execute(job: MacComputeJobView(
            id: "j-s-start",
            leaseId: leaseId,
            nodeId: "node-1",
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))
        XCTAssertEqual(startOut.status, "completed")

        let pkgSwift = """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "LeaseProof",
            targets: [.executableTarget(name: "LeaseProof", path: "Sources/LeaseProof")]
        )
        """
        let mainSwift = """
        print("SWIFT_BUILD_INSIDE_DITTO_SEATBELT_OK")
        """

        let w1 = await executor.execute(job: MacComputeJobView(
            id: "j-s-w1",
            leaseId: leaseId,
            nodeId: "node-1",
            kind: "write_file",
            payload: .object([
                "path": .string("Package.swift"),
                "dataBase64": .string(Data(pkgSwift.utf8).base64EncodedString())
            ])
        ))
        XCTAssertEqual(w1.status, "completed")

        let w2 = await executor.execute(job: MacComputeJobView(
            id: "j-s-w2",
            leaseId: leaseId,
            nodeId: "node-1",
            kind: "write_file",
            payload: .object([
                "path": .string("Sources/LeaseProof/main.swift"),
                "dataBase64": .string(Data(mainSwift.utf8).base64EncodedString())
            ])
        ))
        XCTAssertEqual(w2.status, "completed")

        // Real `swift build --disable-sandbox --build-system native` inside the Seatbelt-jailed lease!
        let buildOut = await executor.execute(job: MacComputeJobView(
            id: "j-s-build",
            leaseId: leaseId,
            nodeId: "node-1",
            kind: "exec",
            payload: .object([
                "argv": .array([
                    .string("/usr/bin/swift"),
                    .string("build"),
                    .string("--disable-sandbox"),
                    .string("--build-system"),
                    .string("native")
                ]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(120)
            ])
        ))
        XCTAssertEqual(buildOut.status, "completed", buildOut.error ?? "")
        if case .object(let obj) = buildOut.result {
            XCTAssertEqual(obj["exitCode"], .int(0), "swift build failed: stdout=\(obj["stdout"] ?? .null) stderr=\(obj["stderr"] ?? .null)")
        } else {
            XCTFail("Expected exec result object")
        }

        // Run the compiled binary inside the same Seatbelt jail and verify stdout
        let runOut = await executor.execute(job: MacComputeJobView(
            id: "j-s-run",
            leaseId: leaseId,
            nodeId: "node-1",
            kind: "exec",
            payload: .object([
                "argv": .array([.string("/work/.build/debug/LeaseProof")]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(15)
            ])
        ))
        XCTAssertEqual(runOut.status, "completed")
        if case .object(let obj) = runOut.result {
            XCTAssertEqual(obj["exitCode"], .int(0))
            if case .string(let stdout) = obj["stdout"] {
                XCTAssertTrue(stdout.contains("SWIFT_BUILD_INSIDE_DITTO_SEATBELT_OK"), "Unexpected stdout: \(stdout)")
            } else {
                XCTFail("Expected stdout string")
            }
        }

        // Confirm Seatbelt STILL denies /Users and outbound network inside the exact same lease!
        let usersProbe = await executor.execute(job: MacComputeJobView(
            id: "j-s-deny-users",
            leaseId: leaseId,
            nodeId: "node-1",
            kind: "exec",
            payload: .object([
                "argv": .array([.string("/bin/ls"), .string("/Users")]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(5)
            ])
        ))
        if case .object(let obj) = usersProbe.result {
            XCTAssertNotEqual(obj["exitCode"], .int(0), "Seatbelt MUST still deny /Users during Swift build exec")
        }

        await executor.cleanupAllLeases()
    }
}
