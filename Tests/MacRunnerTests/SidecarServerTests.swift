import Darwin
import Foundation
import XCTest
@testable import MacRunner

final class SidecarServerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-sidecar-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    private func makeTestServer(
        token: String = "test-sidecar-secret-token-9f8e7d6c",
        port: UInt16 = 0,
        exitOnStdinEOF: Bool = false,
        parentPID: pid_t? = nil,
        stdinFD: Int32 = STDIN_FILENO,
        settings: AppSettings = .default,
        powerState: PowerState? = PowerState(isOnBattery: false, batteryLevel: 100),
        parentAliveChecker: @escaping SidecarServer.ParentAliveChecker = SidecarWatchdog.isProcessAlive
    ) -> SidecarServer {
        let vmDir = tempDir.appendingPathComponent("vms-\(UUID().uuidString)", isDirectory: true)
        let attestDir = tempDir.appendingPathComponent("attest-\(UUID().uuidString)", isDirectory: true)
        let cloneManager = APFSCloneManager(rootDirectory: vmDir)
        let vmManager = MacOSVMManager(
            driver: StubSidecarVMDriver(),
            cloneManager: cloneManager,
            applyNetworkRulesDryRun: true
        )
        let attestation = HardwareAttestationService(
            storageDirectory: attestDir,
            forceSoftwareFallback: true
        )
        let node = ComputeNode(
            vmManager: vmManager,
            attestationService: attestation,
            operatingMode: .idleOnly
        )

        let config = SidecarConfiguration(
            port: port,
            token: token,
            exitOnStdinEOF: exitOnStdinEOF,
            parentPID: parentPID,
            operatingMode: .idleOnly,
            version: "1.25.1-test",
            parentPollIntervalNanoseconds: 50_000_000
        )

        return SidecarServer(
            configuration: config,
            computeNode: node,
            settingsProvider: { settings },
            powerStateProvider: { powerState },
            postureProvider: { service, teamID in
                HostSecurityPosture.build(
                    sip: SIPStatus(
                        isEnabled: true,
                        rawConfig: 0,
                        relaxedFlags: [],
                        csrutilOutput: "System Integrity Protection status: enabled.",
                        source: "test"
                    ),
                    ssv: SSVStatus(
                        authenticatedRootEnabled: true,
                        rootMountedFromSealedSnapshot: true,
                        rootMountSource: "/dev/disk3s1s1",
                        statusOutput: "Authenticated Root status: enabled"
                    ),
                    bootSecurity: .fullSecurity,
                    bootSecuritySource: "test",
                    codeSignature: CodeSignaturePosture(
                        isValid: true,
                        isHardenedRuntime: true,
                        hasGetTaskAllow: false,
                        isAdHocSigned: false,
                        teamIdentifier: teamID ?? "TEAMTEST01",
                        signingIdentifier: "com.omniaura.mac-runner",
                        binarySHA256: "0123456789abcdef",
                        executablePath: "/usr/local/bin/mac-runner",
                        validationError: nil
                    ),
                    debuggerAttached: false,
                    denyAttachResult: .enforced,
                    mdm: .unenrolled,
                    secureEnclaveAvailable: true,
                    secureEnclaveKeyBacked: (try? service.keyBacking) == .secureEnclave,
                    vmLockdownCompliant: true,
                    expectedTeamID: teamID
                )
            },
            stdinFD: stdinFD,
            parentAliveChecker: parentAliveChecker
        )
    }

    private func sendRequest(
        port: UInt16,
        method: String,
        path: String,
        token: String? = nil,
        rawAuthorizationHeader: String? = nil,
        body: Data? = nil
    ) async throws -> (statusCode: Int, headers: [AnyHashable: Any], body: Data) {
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let rawAuthorizationHeader {
            req.setValue(rawAuthorizationHeader, forHTTPHeaderField: "Authorization")
        } else if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: req)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http.statusCode, http.allHeaderFields, data)
    }

    private func makeISO8601Decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Auth & CLI Parsing Tests

    func testConstantTimeEqualAndBearerVerification() {
        XCTAssertTrue(SidecarAuth.constantTimeEqual("abc123", "abc123"))
        XCTAssertFalse(SidecarAuth.constantTimeEqual("abc123", "abc124"))
        XCTAssertFalse(SidecarAuth.constantTimeEqual("abc123", "abc1234"))
        XCTAssertFalse(SidecarAuth.constantTimeEqual("abc123", ""))
        XCTAssertTrue(SidecarAuth.constantTimeEqual("", ""))

        let token = "super-secret-token-42"
        XCTAssertTrue(SidecarAuth.verifyBearerHeader("Bearer \(token)", expectedToken: token))
        XCTAssertTrue(SidecarAuth.verifyBearerHeader("bearer \(token)", expectedToken: token))
        XCTAssertFalse(SidecarAuth.verifyBearerHeader("Bearer wrong-token", expectedToken: token))
        XCTAssertFalse(SidecarAuth.verifyBearerHeader("Basic \(token)", expectedToken: token))
        XCTAssertFalse(SidecarAuth.verifyBearerHeader(token, expectedToken: token))
        XCTAssertFalse(SidecarAuth.verifyBearerHeader(nil, expectedToken: token))
        XCTAssertFalse(SidecarAuth.verifyBearerHeader("Bearer ", expectedToken: ""))
    }

    func testSidecarCommandParsingEnforcesSecurityInvariants() {
        // Missing SIDECAR_TOKEN fails
        switch SidecarCommand.parse([], environment: [:]) {
        case .success:
            XCTFail("Expected missing SIDECAR_TOKEN to fail")
        case .failure(let err):
            XCTAssertTrue(err.text.contains("SIDECAR_TOKEN"))
        }

        let validToken = "a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6"

        // Passing token via CLI flag is explicitly rejected
        switch SidecarCommand.parse(["--token", "leak"], environment: ["SIDECAR_TOKEN": validToken]) {
        case .success:
            XCTFail("Expected --token flag to be rejected")
        case .failure(let err):
            XCTAssertTrue(err.text.contains("environment variable only"))
        }

        // Non-loopback host is explicitly rejected
        switch SidecarCommand.parse(["--host", "0.0.0.0"], environment: ["SIDECAR_TOKEN": validToken]) {
        case .success:
            XCTFail("Expected non-loopback host to be rejected")
        case .failure(let err):
            XCTAssertTrue(err.text.contains("127.0.0.1"))
        }

        // Valid environment + CLI options succeed
        let parsed = SidecarCommand.parse(
            ["--port", "18443", "--mode", "dedicated", "--host", "127.0.0.1"],
            environment: [
                "SIDECAR_TOKEN": validToken,
                "SIDECAR_PORT": "9999",
                "SIDECAR_EXIT_ON_STDIN_EOF": "1",
                "SIDECAR_PARENT_PID": "4242"
            ]
        )
        guard case .success(let cmd) = parsed else {
            XCTFail("Expected valid SidecarCommand parse, got \(parsed)")
            return
        }
        XCTAssertEqual(cmd.port, 18443)
        XCTAssertEqual(cmd.token, validToken)
        XCTAssertTrue(cmd.exitOnStdinEOF)
        XCTAssertEqual(cmd.parentPID, 4242)
        XCTAssertEqual(cmd.operatingMode, .dedicated)
    }

    // MARK: - Loopback Binding & Authentication Tests

    func testLoopbackBindingAndUnauthorizedRequestsReturn401() async throws {
        let token = "token-auth-test-777-888-999-aabbccdd"
        let server = makeTestServer(token: token)
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        XCTAssertEqual(ready.status, "ready")
        XCTAssertEqual(ready.host, "127.0.0.1")
        XCTAssertGreaterThan(ready.port, 0)
        XCTAssertEqual(ready.pid, getpid())
        XCTAssertEqual(ready.version, "1.25.1-test")

        // Missing token -> 401
        let missing = try await sendRequest(port: ready.port, method: "GET", path: "/v1/health")
        XCTAssertEqual(missing.statusCode, 401)
        let missingErr = try JSONDecoder().decode(SidecarErrorResponse.self, from: missing.body)
        XCTAssertEqual(missingErr.error, "unauthorized")

        // Wrong token -> 401
        let wrong = try await sendRequest(port: ready.port, method: "GET", path: "/v1/status", token: "wrong-token")
        XCTAssertEqual(wrong.statusCode, 401)

        // Wrong auth scheme -> 401
        let wrongScheme = try await sendRequest(
            port: ready.port,
            method: "POST",
            path: "/v1/pause",
            rawAuthorizationHeader: "Basic \(token)"
        )
        XCTAssertEqual(wrongScheme.statusCode, 401)

        await server.stop()
    }

    func testServerRefusesToStartWithEmptyToken() async {
        let server = makeTestServer(token: "")
        do {
            _ = try await server.start()
            XCTFail("Expected missingToken error")
        } catch let error as SidecarServerError {
            XCTAssertEqual(error, .missingToken)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Endpoint Tests

    func testHealthStatusAttestPauseResumeEndpoints() async throws {
        let token = "endpoint-test-token-12345-67890-abcdef"
        var settings = AppSettings.default
        settings.pauseOnBattery = true
        settings.batteryPauseThreshold = 25
        settings.quietHours = QuietHours(enabled: false, start: "22:00", end: "06:00")

        let server = makeTestServer(
            token: token,
            settings: settings,
            powerState: PowerState(isOnBattery: false, batteryLevel: 88)
        )
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        let decoder = makeISO8601Decoder()

        // 1. GET /v1/health
        let healthRes = try await sendRequest(port: ready.port, method: "GET", path: "/v1/health", token: token)
        XCTAssertEqual(healthRes.statusCode, 200)
        let health = try decoder.decode(SidecarHealthResponse.self, from: healthRes.body)
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.host, "127.0.0.1")
        XCTAssertEqual(health.port, ready.port)
        XCTAssertEqual(health.pid, getpid())
        XCTAssertFalse(health.paused)

        // 2. GET /v1/status
        let statusRes = try await sendRequest(port: ready.port, method: "GET", path: "/v1/status", token: token)
        XCTAssertEqual(statusRes.statusCode, 200)
        let status = try decoder.decode(SidecarStatusResponse.self, from: statusRes.body)
        XCTAssertEqual(status.vmSlots.summary, "0/2")
        XCTAssertEqual(status.vmSlots.activeSlots, 0)
        XCTAssertEqual(status.vmSlots.maxSlots, 2)
        XCTAssertFalse(status.paused)
        XCTAssertTrue(status.admittingLeases)
        XCTAssertTrue(status.activeLeases.isEmpty)
        XCTAssertEqual(status.battery.batteryLevel, 88)
        XCTAssertTrue(status.battery.pauseOnBatteryEnabled)
        XCTAssertEqual(status.battery.batteryPauseThreshold, 25)
        XCTAssertFalse(status.battery.lowBatteryPaused)
        XCTAssertTrue(status.quietHours.configured)
        XCTAssertFalse(status.quietHours.enabled)
        XCTAssertFalse(status.capabilities.chipModel.isEmpty)
        XCTAssertTrue(status.hostSecurityPosture.sip.isStrictlyEnabled)

        // 3. POST /v1/attest
        let attestBody = try JSONSerialization.data(withJSONObject: [
            "challenge": "live-challenge-nonce-9876",
            "tier": "tier2"
        ])
        let attestRes = try await sendRequest(
            port: ready.port,
            method: "POST",
            path: "/v1/attest",
            token: token,
            body: attestBody
        )
        XCTAssertEqual(attestRes.statusCode, 200)
        let report = try decoder.decode(AttestationReport.self, from: attestRes.body)
        XCTAssertEqual(report.payload.challengeNonce, "live-challenge-nonce-9876")
        XCTAssertEqual(report.payload.securityTier, .tier2Confidential)
        XCTAssertNotNil(report.payload.hostSecurityPosture)
        XCTAssertTrue(
            HardwareAttestationService.verify(report, expectedChallenge: "live-challenge-nonce-9876"),
            "AttestationReport signature must verify cleanly"
        )

        // 4. POST /v1/pause
        let pauseRes = try await sendRequest(port: ready.port, method: "POST", path: "/v1/pause", token: token)
        XCTAssertEqual(pauseRes.statusCode, 200)
        let paused = try decoder.decode(SidecarPauseResponse.self, from: pauseRes.body)
        XCTAssertEqual(paused.status, "paused")
        XCTAssertTrue(paused.paused)

        // Status reflects paused state and rejects new leases
        let statusAfterPauseRes = try await sendRequest(port: ready.port, method: "GET", path: "/v1/status", token: token)
        let statusAfterPause = try decoder.decode(SidecarStatusResponse.self, from: statusAfterPauseRes.body)
        XCTAssertTrue(statusAfterPause.paused)
        XCTAssertFalse(statusAfterPause.admittingLeases)
        XCTAssertTrue(statusAfterPause.blockedReasons.contains(.hostPaused))

        // 5. POST /v1/resume
        let resumeRes = try await sendRequest(port: ready.port, method: "POST", path: "/v1/resume", token: token)
        XCTAssertEqual(resumeRes.statusCode, 200)
        let resumed = try decoder.decode(SidecarPauseResponse.self, from: resumeRes.body)
        XCTAssertEqual(resumed.status, "running")
        XCTAssertFalse(resumed.paused)

        let statusAfterResumeRes = try await sendRequest(port: ready.port, method: "GET", path: "/v1/status", token: token)
        let statusAfterResume = try decoder.decode(SidecarStatusResponse.self, from: statusAfterResumeRes.body)
        XCTAssertFalse(statusAfterResume.paused)
        XCTAssertTrue(statusAfterResume.admittingLeases)

        // 6. Unknown route -> 404, wrong method -> 405
        let notFound = try await sendRequest(port: ready.port, method: "GET", path: "/v1/does-not-exist", token: token)
        XCTAssertEqual(notFound.statusCode, 404)

        let wrongMethod = try await sendRequest(port: ready.port, method: "GET", path: "/v1/pause", token: token)
        XCTAssertEqual(wrongMethod.statusCode, 405)

        await server.stop()
    }

    func testShutdownEndpointStopsServerCleanly() async throws {
        let token = "shutdown-test-token-1234567890-abcdef"
        let server = makeTestServer(token: token)
        let ready = try await server.start()

        let waitTask = Task {
            await server.waitUntilStopped()
        }

        let res = try await sendRequest(port: ready.port, method: "POST", path: "/v1/shutdown", token: token)
        XCTAssertEqual(res.statusCode, 200)
        let payload = try makeISO8601Decoder().decode(SidecarShutdownResponse.self, from: res.body)
        XCTAssertEqual(payload.status, "shutting_down")
        XCTAssertEqual(payload.pid, getpid())

        await waitTask.value
        let stillRunning = await server.running
        XCTAssertFalse(stillRunning)
    }

    // MARK: - Orphan Protection Watchdogs

    func testStdinEOFWatchdogStopsServerCleanly() async throws {
        var pipeFDs: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&pipeFDs), 0)
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        defer {
            Darwin.close(readFD)
        }

        let server = makeTestServer(
            token: "stdin-eof-token-1234567890-abcdef",
            exitOnStdinEOF: true,
            stdinFD: readFD
        )
        _ = try await server.start()

        let waitTask = Task {
            await server.waitUntilStopped()
        }

        // Closing the write end triggers EOF on readFD
        Darwin.close(writeFD)

        await waitTask.value
        let stillRunning = await server.running
        XCTAssertFalse(stillRunning)
    }

    func testParentPIDWatchdogStopsServerWhenParentExits() async throws {
        let parentAlive = AtomicFlag(true)
        let server = makeTestServer(
            token: "parent-pid-token-1234567890-abcdef",
            parentPID: 999_991,
            parentAliveChecker: { _ in parentAlive.get() }
        )
        _ = try await server.start()

        let waitTask = Task {
            await server.waitUntilStopped()
        }

        parentAlive.set(false)

        await waitTask.value
        let stillRunning = await server.running
        XCTAssertFalse(stillRunning)
    }
}

private actor StubSidecarVMDriver: MacOSVMDriver {
    nonisolated let driverName = "stub-sidecar"
    private var runningIDs: Set<UUID> = []

    nonisolated func checkHostSupport() throws {}

    func startVM(_ instance: VMInstance) async throws {
        runningIDs.insert(instance.id)
    }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        runningIDs.remove(id)
    }

    func isRunning(id: UUID) async -> Bool {
        runningIDs.contains(id)
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        nil
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) {
        self.value = value
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}
