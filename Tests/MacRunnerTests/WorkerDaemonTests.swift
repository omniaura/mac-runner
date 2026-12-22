import Darwin
import Foundation
import XCTest
@testable import MacRunner

final class WorkerDaemonTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        // Place test workspace under system temporaryDirectory (/var/folders -> /private/var/folders),
        // strictly outside /Users so Seatbelt profiles denying /Users never collide with the lease root.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ditto-worker-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - 1. DittoEgressRelayClient Authenticated Handshake & Ping Tests

    func testRelayClientAuthenticatedHandshakeAndPingRoundTrip() throws {
        let expectedToken = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJub2RlLXRlc3QtMSJ9.valid-sig"
        let server = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: expectedToken,
            nodeId: "node-test-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 900,
            egressIp: "52.10.20.30",
            forwardedFrames: 42,
            droppedFrames: 3
        ))
        defer { server.stop() }

        let client = DittoEgressRelayClient(endpoint: "tcp://127.0.0.1:\(server.port)")
        let auth = try client.connectAndAuthenticate(sessionToken: expectedToken, timeoutSeconds: 5)

        XCTAssertTrue(client.isConnected)
        XCTAssertTrue(client.isAuthenticated)
        XCTAssertEqual(auth.nodeId, "node-test-1")
        XCTAssertEqual(auth.egressIp, "52.10.20.30")
        XCTAssertGreaterThan(auth.expiresAt, Int64(Date().timeIntervalSince1970))

        let pong = try client.ping()
        XCTAssertEqual(pong.nodeId, "node-test-1")
        XCTAssertEqual(pong.forwardedFrames, 42)
        XCTAssertEqual(pong.droppedFrames, 3)
        XCTAssertEqual(pong.egressIp, "52.10.20.30")

        // Verify raw data frame round-trip still works on the same authenticated socket.
        let sampleFrame = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02])
        try client.sendFrame(sampleFrame)
        let echoed = client.receiveFrame()
        XCTAssertEqual(echoed, sampleFrame)

        client.disconnect()
        XCTAssertFalse(client.isConnected)
        XCTAssertFalse(client.isAuthenticated)
    }

    func testRelayClientRejectsAuthErrorFailClosed() throws {
        let secretToken = "eyJhbGciOiJIUzI1NiJ9.super-secret-payload.bad-sig"
        let server = try MockLoopbackRelayServer(mode: .rejectAuthError("invalid jwt signature"))
        defer { server.stop() }

        let client = DittoEgressRelayClient(endpoint: "127.0.0.1:\(server.port)")
        XCTAssertThrowsError(try client.connectAndAuthenticate(sessionToken: secretToken, timeoutSeconds: 5)) { error in
            guard case EgressRelayError.authenticationFailed(let reason) = error else {
                return XCTFail("Expected EgressRelayError.authenticationFailed, got \(error)")
            }
            XCTAssertTrue(reason.contains("invalid jwt signature"), "Unexpected reason: \(reason)")
            XCTAssertFalse(error.localizedDescription.contains(secretToken), "Error must never leak sessionToken")
        }

        XCTAssertFalse(client.isConnected, "Client must disconnect fail-closed on auth_error")
        XCTAssertFalse(client.isAuthenticated)
    }

    func testRelayClientRejectsClosedSocketAndMalformedJSONFailClosed() throws {
        // 1. Abrupt EOF after receiving auth frame
        let eofServer = try MockLoopbackRelayServer(mode: .closeImmediately)
        defer { eofServer.stop() }

        let eofClient = DittoEgressRelayClient(endpoint: "127.0.0.1:\(eofServer.port)")
        XCTAssertThrowsError(try eofClient.connectAndAuthenticate(sessionToken: "tok-eof", timeoutSeconds: 3)) { error in
            guard case EgressRelayError.authenticationFailed = error else {
                return XCTFail("Expected authenticationFailed on EOF, got \(error)")
            }
        }
        XCTAssertFalse(eofClient.isConnected)

        // 2. Malformed JSON response
        let garbageServer = try MockLoopbackRelayServer(mode: .sendRawFrame(Data("not-json{".utf8)))
        defer { garbageServer.stop() }

        let garbageClient = DittoEgressRelayClient(endpoint: "127.0.0.1:\(garbageServer.port)")
        XCTAssertThrowsError(try garbageClient.connectAndAuthenticate(sessionToken: "tok-badjson", timeoutSeconds: 3)) { error in
            guard case EgressRelayError.authenticationFailed = error else {
                return XCTFail("Expected authenticationFailed on malformed JSON, got \(error)")
            }
        }
        XCTAssertFalse(garbageClient.isConnected)
    }

    func testRelayEndpointNormalization() throws {
        XCTAssertEqual(try DittoEgressRelayClient.normalizeEndpoint("tcp://127.0.0.1:443"), "127.0.0.1:443")
        XCTAssertEqual(try DittoEgressRelayClient.normalizeEndpoint("egress.ditto.network:8443"), "egress.ditto.network:8443")
        // Reject tls:// fail-closed until TLS transport is implemented so credentials are never downgraded to plaintext TCP.
        XCTAssertThrowsError(try DittoEgressRelayClient.normalizeEndpoint("tls://egress.ditto.network:443/"))
        XCTAssertThrowsError(try DittoEgressRelayClient.normalizeEndpoint("http://bad-scheme.example:443"))
        XCTAssertThrowsError(try DittoEgressRelayClient.normalizeEndpoint("not-an-endpoint"))
    }

    // MARK: - 2. WorkerCommand CLI Parsing Tests

    func testWorkerCommandParsingDefaultsAndSecurityRejections() throws {
        let env = ["DITTO_API_TOKEN": "ditto_test_bearer_token_987654321"]

        // Defaults: owner_only + ditto_relay + virtualization
        let parsed = try WorkerCommand.parse([
            "--backend-url", "https://api.ditto.network"
        ], environment: env).get()

        XCTAssertEqual(parsed.backendURL.absoluteString, "https://api.ditto.network")
        XCTAssertEqual(parsed.accessPolicy, .ownerOnly)
        XCTAssertEqual(parsed.egressPolicy, .dittoRelay)
        XCTAssertEqual(parsed.driver, .virtualization)
        XCTAssertEqual(parsed.pollIntervalMs, 500)
        XCTAssertEqual(parsed.heartbeatIntervalSec, 30)
        XCTAssertEqual(parsed.maxSlots, 2)
        XCTAssertFalse(parsed.sandbox)
        XCTAssertFalse(parsed.allowDevAttestation)
        XCTAssertFalse(parsed.selfTestRelay)

        // Token redaction in config description
        let daemonCfg = parsed.toDaemonConfig()
        XCTAssertFalse(daemonCfg.description.contains("ditto_test_bearer_token_987654321"))
        XCTAssertTrue(daemonCfg.description.contains("<redacted>"))
        XCTAssertNil(daemonCfg.operatorConsent, "Consent must NOT be fabricated unless --accept-compute-risks is explicitly passed")

        let consented = try WorkerCommand.parse([
            "--backend-url", "https://api.ditto.network",
            "--accept-compute-risks"
        ], environment: env).get()
        XCTAssertTrue(consented.acceptComputeRisks)
        XCTAssertEqual(consented.toDaemonConfig().operatorConsent?.isComplete, true)

        // Fail-closed reject direct_residential egress policy
        let directRes = WorkerCommand.parse([
            "--backend-url", "https://api.ditto.network",
            "--egress-policy", "direct_residential"
        ], environment: env)
        if case .success = directRes {
            XCTFail("Expected --egress-policy direct_residential to be fail-closed rejected")
        }

        // Reject secret via CLI flags (--bearer-token, --token, --api-token)
        for forbiddenFlag in ["--bearer-token", "--token", "--api-token", "--auth-token", "--secret"] {
            let flagRes = WorkerCommand.parse([
                "--backend-url", "https://api.ditto.network",
                forbiddenFlag, "leaked-on-argv"
            ], environment: env)
            if case .success = flagRes {
                XCTFail("Expected \(forbiddenFlag) to be rejected")
            }
        }

        // Reject missing DITTO_API_TOKEN env var
        let missingTokenRes = WorkerCommand.parse([
            "--backend-url", "https://api.ditto.network"
        ], environment: [:])
        if case .success = missingTokenRes {
            XCTFail("Expected missing DITTO_API_TOKEN to fail")
        }

        // Reject non-loopback plain http://
        let remoteHTTPRes = WorkerCommand.parse([
            "--backend-url", "http://api.ditto.network"
        ], environment: env)
        if case .success = remoteHTTPRes {
            XCTFail("Expected non-loopback plain http:// backend URL to fail")
        }

        // Accept loopback http://127.0.0.1 with sandboxed-workspace + options
        let full = try WorkerCommand.parse([
            "--backend-url", "http://127.0.0.1:8080",
            "--access-policy", "owner_only",
            "--egress-policy", "ditto_relay",
            "--driver", "sandboxed-workspace",
            "--sandbox",
            "--lease-root", "/tmp/ditto-leases",
            "--poll-interval-ms", "150",
            "--heartbeat-interval-sec", "10",
            "--max-slots", "1",
            "--ready-file", "/tmp/ditto-ready.json",
            "--self-test-relay",
            "--allow-dev-attestation"
        ], environment: env).get()

        XCTAssertEqual(full.driver, .sandboxedWorkspace)
        XCTAssertTrue(full.sandbox)
        XCTAssertEqual(full.leaseRoot, "/tmp/ditto-leases")
        XCTAssertEqual(full.pollIntervalMs, 150)
        XCTAssertEqual(full.heartbeatIntervalSec, 10)
        XCTAssertEqual(full.maxSlots, 1)
        XCTAssertEqual(full.readyFilePath, "/tmp/ditto-ready.json")
        XCTAssertTrue(full.selfTestRelay)
        XCTAssertTrue(full.allowDevAttestation)
        XCTAssertTrue(full.isLoopbackBackend)
        XCTAssertEqual(full.controlPlaneEndpoint(), "127.0.0.1:8080")

        // Reject invalid access-policy
        let badAccess = WorkerCommand.parse([
            "--backend-url", "https://api.ditto.network",
            "--access-policy", "everyone"
        ], environment: env)
        if case .success = badAccess {
            XCTFail("Expected invalid --access-policy to fail")
        }
    }

    // MARK: - 3. SandboxedWorkspaceExecutor Jail & Real Seatbelt Exec Tests

    func testSandboxedWorkspacePreventsTraversalAndRunsSeatbeltExec() async throws {
        let leaseRoot = tempDir.appendingPathComponent("leases", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true
        )
        let leaseId = "lease-jail-test-01"

        // 1. start_vm
        let startOutcome = await executor.execute(job: makeJob(
            id: "job-start",
            leaseId: leaseId,
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))
        XCTAssertEqual(startOutcome.status, "completed", "start_vm error: \(startOutcome.error ?? "")")
        let countAfterStart = await executor.activeLeaseCount
        XCTAssertEqual(countAfterStart, 1)

        // 2. Reject traversal paths on write_file and read_file
        let forbiddenPaths = [
            "../../etc/passwd",
            "/etc/passwd",
            "/Users/victim/.ssh/id_rsa",
            "/work/../../etc/passwd",
            "sub/../../../escape.txt"
        ]
        for badPath in forbiddenPaths {
            let writeAttempt = await executor.execute(job: makeJob(
                id: "job-bad-write",
                leaseId: leaseId,
                kind: "write_file",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "path": .string(badPath),
                    "dataBase64": .string(Data("pwned".utf8).base64EncodedString())
                ])
            ))
            XCTAssertEqual(writeAttempt.status, "failed", "write_file MUST reject '\(badPath)'")

            let readAttempt = await executor.execute(job: makeJob(
                id: "job-bad-read",
                leaseId: leaseId,
                kind: "read_file",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "path": .string(badPath)
                ])
            ))
            XCTAssertEqual(readAttempt.status, "failed", "read_file MUST reject '\(badPath)'")
        }

        // 3. Reject symlink escape inside lease workspace
        let workDir = try await executor.leaseWorkDirectory(for: leaseId)
        let escapeSymlink = (workDir as NSString).appendingPathComponent("evil-link")
        try FileManager.default.createSymbolicLink(atPath: escapeSymlink, withDestinationPath: "/etc/hosts")

        let symlinkRead = await executor.execute(job: makeJob(
            id: "job-symlink-read",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/evil-link")
            ])
        ))
        XCTAssertEqual(symlinkRead.status, "failed", "read_file MUST reject symlink escaping lease jail")

        let symlinkWrite = await executor.execute(job: makeJob(
            id: "job-symlink-write",
            leaseId: leaseId,
            kind: "write_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("evil-link"),
                "dataBase64": .string(Data("overwrite".utf8).base64EncodedString())
            ])
        ))
        XCTAssertEqual(symlinkWrite.status, "failed", "write_file MUST reject writing through symlink")

        // 4. Valid write_file + read_file + missing file notFound contract
        let helloBytes = Data("hello from ditto mac compute\n".utf8)
        let writeOK = await executor.execute(job: makeJob(
            id: "job-write",
            leaseId: leaseId,
            kind: "write_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/nested/input.txt"),
                "dataBase64": .string(helloBytes.base64EncodedString())
            ])
        ))
        XCTAssertEqual(writeOK.status, "completed", "write_file failed: \(writeOK.error ?? "")")

        let readOK = await executor.execute(job: makeJob(
            id: "job-read",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("nested/input.txt"),
                "maxBytes": .int(1024)
            ])
        ))
        XCTAssertEqual(readOK.status, "completed")
        if case .object(let obj) = readOK.result, case .string(let b64) = obj["dataBase64"] {
            XCTAssertEqual(Data(base64Encoded: b64), helloBytes)
        } else {
            XCTFail("Expected dataBase64 in read_file result, got \(String(describing: readOK.result))")
        }

        let missingRead = await executor.execute(job: makeJob(
            id: "job-read-missing",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("does-not-exist.txt")
            ])
        ))
        XCTAssertEqual(missingRead.status, "completed")
        if case .object(let obj) = missingRead.result {
            XCTAssertEqual(obj["notFound"], .bool(true))
        } else {
            XCTFail("Expected notFound:true for missing file")
        }

        // 5. Real exec under Seatbelt: exact exitCode/stdout/stderr contract
        let execOutcome = await executor.execute(job: makeJob(
            id: "job-exec-ok",
            leaseId: leaseId,
            kind: "exec",
            payload: .object([
                "leaseId": .string(leaseId),
                "argv": .array([
                    .string("/bin/sh"),
                    .string("-c"),
                    .string("cat nested/input.txt && printf 'err-line' >&2 && exit 0")
                ]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(10)
            ])
        ))
        XCTAssertEqual(execOutcome.status, "completed", "exec failed: \(execOutcome.error ?? "")")
        if case .object(let obj) = execOutcome.result {
            XCTAssertEqual(obj["exitCode"], .int(0))
            XCTAssertEqual(obj["stdout"], .string("hello from ditto mac compute\n"))
            XCTAssertEqual(obj["stderr"], .string("err-line"))
            XCTAssertEqual(obj["timedOut"], .bool(false))
        } else {
            XCTFail("Unexpected exec result: \(String(describing: execOutcome.result))")
        }

        // 6. Verify Seatbelt confinement blocks /Users listing from inside exec
        let probeUsers = await executor.execute(job: makeJob(
            id: "job-exec-seatbelt-users",
            leaseId: leaseId,
            kind: "exec",
            payload: .object([
                "leaseId": .string(leaseId),
                "argv": .array([.string("/bin/ls"), .string("/Users")]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(10)
            ])
        ))
        XCTAssertEqual(probeUsers.status, "completed")
        if case .object(let obj) = probeUsers.result, case .int(let code) = obj["exitCode"] {
            XCTAssertNotEqual(code, 0, "Seatbelt exec MUST deny reading /Users")
        } else {
            XCTFail("Unexpected seatbelt probe result")
        }

        // 7. stop_vm cleans up the lease workspace
        let stopOutcome = await executor.execute(job: makeJob(
            id: "job-stop",
            leaseId: leaseId,
            kind: "stop_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))
        XCTAssertEqual(stopOutcome.status, "completed")
        let countAfterStop = await executor.activeLeaseCount
        XCTAssertEqual(countAfterStop, 0)
        let leaseDir = try await executor.leaseBaseDirectory(for: leaseId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaseDir))
    }

    // MARK: - 4. Full End-to-End Worker Loop Against Loopback HTTP Backend + Loopback TCP Relay

    func testFullWorkerLifecycleChallengeEnrollRelayPollExecuteDrain() async throws {
        let apiToken = "ditto_e2e_bearer_token_abc123xyz"
        let relayJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJub2RlLWUyZS0xIn0.mock-hmac"
        let leaseId = "lease-e2e-42"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-e2e-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 900,
            egressIp: "54.123.45.67",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let queuedJobs: [MacComputeJobView] = [
            makeJob(
                id: "job-1-start",
                leaseId: leaseId,
                nodeId: "node-e2e-1",
                kind: "start_vm",
                payload: .object(["leaseId": .string(leaseId), "vcpu": .int(2), "memoryGib": .int(4)])
            ),
            makeJob(
                id: "job-2-write",
                leaseId: leaseId,
                nodeId: "node-e2e-1",
                kind: "write_file",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "path": .string("/work/greeting.txt"),
                    "dataBase64": .string(Data("hello-worker".utf8).base64EncodedString())
                ])
            ),
            makeJob(
                id: "job-3-exec",
                leaseId: leaseId,
                nodeId: "node-e2e-1",
                kind: "exec",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "argv": .array([
                        .string("/bin/sh"),
                        .string("-c"),
                        .string("tr 'a-z' 'A-Z' < greeting.txt > upper.txt && cat upper.txt")
                    ]),
                    "cwd": .string("/work"),
                    "timeoutSeconds": .int(10)
                ])
            ),
            makeJob(
                id: "job-4-read",
                leaseId: leaseId,
                nodeId: "node-e2e-1",
                kind: "read_file",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "path": .string("/work/upper.txt"),
                    "maxBytes": .int(1024)
                ])
            ),
            makeJob(
                id: "job-5-stop",
                leaseId: leaseId,
                nodeId: "node-e2e-1",
                kind: "stop_vm",
                payload: .object(["leaseId": .string(leaseId)])
            )
        ]

        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-e2e-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: queuedJobs
        )
        defer { backendServer.stop() }

        let leaseRoot = tempDir.appendingPathComponent("e2e-leases", isDirectory: true)
        let readyFile = tempDir.appendingPathComponent("worker-ready.json")

        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            accessPolicy: .ownerOnly,
            egressPolicy: .dittoRelay,
            driver: .sandboxedWorkspace,
            sandbox: false,
            leaseRoot: leaseRoot.path,
            pollIntervalMs: 30,
            heartbeatIntervalSec: 30,
            maxSlots: 2,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true,
            selfTestRelay: false,
            readyFilePath: readyFile.path,
            relayTimeoutSeconds: 5
        )

        let daemon = try WorkerDaemon(config: config, logger: { _ in })
        let runTask = Task {
            try await daemon.run()
        }

        // Wait until all 5 jobs complete on the mock backend.
        let deadline = Date().addingTimeInterval(15)
        while backendServer.completedJobs.count < queuedJobs.count && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(backendServer.completedJobs.count, queuedJobs.count, "All 5 jobs should complete")

        // Verify ready file was written deterministically before shutdown.
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path))
        let readyData = try Data(contentsOf: readyFile)
        let readyStatus = try JSONDecoder().decode(WorkerReadyStatus.self, from: readyData)
        XCTAssertEqual(readyStatus.nodeId, "node-e2e-1")
        XCTAssertEqual(readyStatus.accessPolicy, "owner_only")
        XCTAssertEqual(readyStatus.egressPolicy, "ditto_relay")
        XCTAssertTrue(readyStatus.relayConnected)
        XCTAssertEqual(readyStatus.relayEgressIp, "54.123.45.67")
        XCTAssertEqual(readyStatus.pid, getpid())

        // Trigger graceful shutdown and await clean drain.
        await daemon.requestStop()
        let finalReady = try await runTask.value
        XCTAssertEqual(finalReady.nodeId, "node-e2e-1")
        let relayStillConnected = await daemon.isRelayConnected
        XCTAssertFalse(relayStillConnected, "Relay must be disconnected after graceful shutdown")

        // Verify exact backend wire sequence & cryptographic attestation signature.
        XCTAssertEqual(backendServer.challengeRequests, 1)
        XCTAssertEqual(backendServer.enrollRequests.count, 1)
        XCTAssertGreaterThanOrEqual(backendServer.heartbeatRequests.count, 1)
        XCTAssertEqual(backendServer.egressSessionRequests, 1)
        XCTAssertEqual(backendServer.drainRequests.count, 1)
        XCTAssertEqual(backendServer.unauthorizedRequests, 0)

        let enroll = try XCTUnwrap(backendServer.enrollRequests.first)
        XCTAssertEqual(enroll.accessPolicy, "owner_only")
        XCTAssertEqual(enroll.egressPolicy, "ditto_relay")
        XCTAssertTrue(enroll.userspaceNetworkIsolated)
        XCTAssertTrue(enroll.egressRelayEnforced)
        XCTAssertEqual(enroll.consent.consentVersion, "mac-compute-v1")
        XCTAssertEqual(Set(enroll.consent.acknowledgedRiskIds), Set(MacComputeConsentInput.requiredRiskIDs))
        XCTAssertTrue(
            HardwareAttestationService.verify(enroll.attestation, expectedChallenge: backendServer.issuedChallenge),
            "Enrolled AttestationReport must verify cryptographically against backend challenge"
        )

        // Verify all 5 job completion payloads match router_broker.go contract.
        let byID = Dictionary(uniqueKeysWithValues: backendServer.completedJobs.map { ($0.jobId, $0.request) })

        let startRes = try XCTUnwrap(byID["job-1-start"])
        XCTAssertEqual(startRes.status, "completed")
        if case .object(let o) = startRes.result {
            XCTAssertEqual(o["leaseId"], .string(leaseId))
            XCTAssertEqual(o["started"], .bool(true))
        } else {
            XCTFail("Invalid start_vm result")
        }

        let writeRes = try XCTUnwrap(byID["job-2-write"])
        XCTAssertEqual(writeRes.status, "completed")
        if case .object(let o) = writeRes.result {
            XCTAssertEqual(o["ok"], .bool(true))
        } else {
            XCTFail("Invalid write_file result")
        }

        let execRes = try XCTUnwrap(byID["job-3-exec"])
        XCTAssertEqual(execRes.status, "completed")
        if case .object(let o) = execRes.result {
            XCTAssertEqual(o["exitCode"], .int(0))
            XCTAssertEqual(o["stdout"], .string("HELLO-WORKER"))
            XCTAssertEqual(o["timedOut"], .bool(false))
        } else {
            XCTFail("Invalid exec result")
        }

        let readRes = try XCTUnwrap(byID["job-4-read"])
        XCTAssertEqual(readRes.status, "completed")
        if case .object(let o) = readRes.result, case .string(let b64) = o["dataBase64"] {
            XCTAssertEqual(String(decoding: Data(base64Encoded: b64) ?? Data(), as: UTF8.self), "HELLO-WORKER")
        } else {
            XCTFail("Invalid read_file result")
        }

        let stopRes = try XCTUnwrap(byID["job-5-stop"])
        XCTAssertEqual(stopRes.status, "completed")
        if case .object(let o) = stopRes.result {
            XCTAssertEqual(o["ok"], .bool(true))
        } else {
            XCTFail("Invalid stop_vm result")
        }
    }

    func testWorkerFailsClosedWhenRelayRejectsJWT() async throws {
        let apiToken = "ditto_failclosed_token"
        let relayServer = try MockLoopbackRelayServer(mode: .rejectAuthError("token expired"))
        defer { relayServer.stop() }

        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-fail-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: "expired-jwt",
            queuedJobs: []
        )
        defer { backendServer.stop() }

        let readyFile = tempDir.appendingPathComponent("should-not-exist-ready.json")
        let leaseRoot = tempDir.appendingPathComponent("fail-leases", isDirectory: true)
        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            accessPolicy: .ownerOnly,
            egressPolicy: .dittoRelay,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            pollIntervalMs: 30,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true,
            readyFilePath: readyFile.path
        )

        let daemon = try WorkerDaemon(config: config, logger: { _ in })
        do {
            _ = try await daemon.run()
            XCTFail("WorkerDaemon must fail closed when Ditto Egress Relay rejects JWT")
        } catch let err as WorkerDaemonError {
            guard case .relayHandshakeFailed = err else {
                return XCTFail("Expected relayHandshakeFailed, got \(err)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: readyFile.path), "Ready file must NOT be written on auth failure")
        XCTAssertEqual(backendServer.pollRequests, 0, "Worker must NEVER poll jobs if relay auth failed")
    }

    func testWorkerSelfTestRelayModeWritesReadyFileAndDrainsCleanly() async throws {
        let apiToken = "ditto_selftest_token_xyz"
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.selftest.sig"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-selftest-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "3.210.10.20",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-selftest-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: []
        )
        defer { backendServer.stop() }

        let readyFile = tempDir.appendingPathComponent("selftest-ready.json")
        let leaseRoot = tempDir.appendingPathComponent("selftest-leases", isDirectory: true)
        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            accessPolicy: .ownerOnly,
            egressPolicy: .dittoRelay,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true,
            selfTestRelay: true,
            readyFilePath: readyFile.path
        )

        let daemon = try WorkerDaemon(config: config, logger: { _ in })
        let ready = try await daemon.run()
        XCTAssertEqual(ready.nodeId, "node-selftest-1")
        XCTAssertTrue(ready.relayConnected)
        XCTAssertEqual(ready.relayEgressIp, "3.210.10.20")
        XCTAssertEqual(backendServer.drainRequests.count, 1)
        XCTAssertEqual(backendServer.pollRequests, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path))
    }

    func testSandboxedWorkspaceExecEnforcesTimeoutAndScrubsEnvAndDeleteVM() async throws {
        let leaseRoot = tempDir.appendingPathComponent("timeout-leases", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true
        )
        let leaseId = "lease-timeout-1"

        _ = await executor.execute(job: makeJob(
            id: "j-start",
            leaseId: leaseId,
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))

        // Verify env scrubbing (no DITTO_API_TOKEN or SIDECAR_TOKEN leaked) and non-zero exit code
        setenv("DITTO_API_TOKEN", "should-never-leak-into-exec", 1)
        defer { unsetenv("DITTO_API_TOKEN") }

        let envExec = await executor.execute(job: makeJob(
            id: "j-env",
            leaseId: leaseId,
            kind: "exec",
            payload: .object([
                "leaseId": .string(leaseId),
                "argv": .array([.string("/bin/sh"), .string("-c"), .string("env && exit 7")]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(5)
            ])
        ))
        XCTAssertEqual(envExec.status, "completed")
        if case .object(let obj) = envExec.result {
            XCTAssertEqual(obj["exitCode"], .int(7))
            if case .string(let stdout) = obj["stdout"] {
                XCTAssertFalse(stdout.contains("DITTO_API_TOKEN"), "DITTO_API_TOKEN must never leak into exec env")
                XCTAssertFalse(stdout.contains("should-never-leak-into-exec"))
            } else {
                XCTFail("Expected stdout string")
            }
        } else {
            XCTFail("Expected exec result object")
        }

        // Verify timeout kills runaway command
        let timeoutExec = await executor.execute(job: makeJob(
            id: "j-timeout",
            leaseId: leaseId,
            kind: "exec",
            payload: .object([
                "leaseId": .string(leaseId),
                "argv": .array([.string("/bin/sleep"), .string("10")]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(1)
            ])
        ))
        XCTAssertEqual(timeoutExec.status, "completed")
        if case .object(let obj) = timeoutExec.result {
            XCTAssertEqual(obj["timedOut"], .bool(true))
            XCTAssertEqual(obj["exitCode"], .int(124))
        } else {
            XCTFail("Expected timeout exec result")
        }

        // Verify delete_vm wipes workspace
        let delOutcome = await executor.execute(job: makeJob(
            id: "j-delete",
            leaseId: leaseId,
            kind: "delete_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))
        XCTAssertEqual(delOutcome.status, "completed")
        let remainingCount = await executor.activeLeaseCount
        XCTAssertEqual(remainingCount, 0)
        let leaseDir = try await executor.leaseBaseDirectory(for: leaseId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaseDir))
    }

    // MARK: - 5. HTTP 429 / 5xx Retry & Poll Backoff + Live SIGTERM Subprocess Drain

    func testCompleteJobRetriesOnHTTP429AndTransient5xx() async throws {
        let apiToken = "ditto_retry_complete_token"
        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-retry-1",
            relayEndpoint: "tcp://127.0.0.1:8443",
            relaySessionToken: "unused",
            queuedJobs: [],
            completeScriptedStatuses: [429, 429, 503]
        )
        defer { backendServer.stop() }

        let client = MacComputeBackendClient(
            baseURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            completeMaxRetries: 5,
            completeRetryBaseDelayNs: 20_000_000 // 20ms, 40ms, 80ms for fast deterministic test
        )

        let req = MacComputeCompleteJobRequest(
            status: "completed",
            error: nil,
            result: .object(["exitCode": .int(0)])
        )
        try await client.completeJob(nodeId: "node-retry-1", jobId: "job-retry-ok", request: req)

        XCTAssertEqual(backendServer.completeAttempts, 4, "Should retry 3 transient errors (429, 429, 503) and succeed on attempt 4")
        XCTAssertEqual(backendServer.completedJobs.count, 1)
        XCTAssertEqual(backendServer.completedJobs.first?.jobId, "job-retry-ok")

        // Non-retryable 400 must fail immediately without burning retries.
        let badServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-retry-1",
            relayEndpoint: "tcp://127.0.0.1:8443",
            relaySessionToken: "unused",
            queuedJobs: [],
            completeScriptedStatuses: [400, 200]
        )
        defer { badServer.stop() }

        let badClient = MacComputeBackendClient(
            baseURL: URL(string: "http://127.0.0.1:\(badServer.port)")!,
            apiToken: apiToken,
            completeMaxRetries: 5,
            completeRetryBaseDelayNs: 20_000_000
        )
        do {
            try await badClient.completeJob(nodeId: "node-retry-1", jobId: "job-bad-req", request: req)
            XCTFail("Expected HTTP 400 to fail without retrying")
        } catch let WorkerDaemonError.httpError(statusCode, _, _, _) {
            XCTAssertEqual(statusCode, 400)
        }
        XCTAssertEqual(badServer.completeAttempts, 1, "HTTP 400 must not be retried")
    }

    func testWorkerPollBacksOffOnHTTP429AndRecovers() async throws {
        let apiToken = "ditto_poll_backoff_token"
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.backoff.sig"
        let leaseId = "lease-backoff-1"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-backoff-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "54.1.2.3",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-backoff-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: [
                makeJob(
                    id: "job-after-429",
                    leaseId: leaseId,
                    nodeId: "node-backoff-1",
                    kind: "start_vm",
                    payload: .object(["leaseId": .string(leaseId)])
                )
            ],
            pollScriptedStatuses: [429]
        )
        defer { backendServer.stop() }

        let leaseRoot = tempDir.appendingPathComponent("backoff-leases", isDirectory: true)
        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            accessPolicy: .ownerOnly,
            egressPolicy: .dittoRelay,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            pollIntervalMs: 30,
            heartbeatIntervalSec: 60,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true
        )

        let daemon = try WorkerDaemon(config: config, logger: { _ in })
        let runTask = Task { try await daemon.run() }

        let deadline = Date().addingTimeInterval(6)
        while backendServer.completedJobs.count < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        await daemon.requestStop()
        _ = try await runTask.value

        XCTAssertEqual(backendServer.completedJobs.count, 1)
        XCTAssertEqual(backendServer.completedJobs.first?.jobId, "job-after-429")
        let timestamps = backendServer.pollTimestamps
        XCTAssertGreaterThanOrEqual(timestamps.count, 2)
        if timestamps.count >= 2 {
            let delta = timestamps[1].timeIntervalSince(timestamps[0])
            XCTAssertGreaterThanOrEqual(delta, 0.8, "Poll loop must back off ~1s after HTTP 429 instead of hammering at 30ms (actual: \(delta)s)")
        }
    }

    func testWorkerCLIHandlesSIGTERMWithoutTrapAndExitsZeroAfterDrain() async throws {
        // Locate the compiled `mac-runner` executable alongside the test bundle in .build/<config>.
        let testBundleDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        let executableCandidates = [
            testBundleDir.appendingPathComponent("mac-runner"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/debug/mac-runner")
        ]
        guard let binaryURL = executableCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("mac-runner executable not found alongside test bundle; run `swift build` first")
        }

        let apiToken = "ditto_sigterm_cli_token_xyz"
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.sigterm.sig"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-sigterm-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "3.93.179.37",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-sigterm-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: []
        )
        defer { backendServer.stop() }

        let readyFile = tempDir.appendingPathComponent("sigterm-ready.json")
        let leaseRoot = tempDir.appendingPathComponent("sigterm-leases", isDirectory: true)

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = [
            "worker",
            "--backend-url", "http://127.0.0.1:\(backendServer.port)",
            "--driver", "sandboxed-workspace",
            "--lease-root", leaseRoot.path,
            "--ready-file", readyFile.path,
            "--poll-interval-ms", "50",
            "--accept-compute-risks",
            "--allow-dev-attestation"
        ]
        var env = ProcessInfo.processInfo.environment
        env["DITTO_API_TOKEN"] = apiToken
        proc.environment = env

        let stderrPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        defer {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }

        // Wait until the worker completes enrollment + relay auth and writes --ready-file.
        let readyDeadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: readyFile.path) && proc.isRunning && Date() < readyDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(proc.isRunning, "Worker exited prematurely before SIGTERM")
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path), "Worker must write --ready-file once live")

        // Send SIGTERM and confirm clean graceful drain + exit status 0 (never SIGTRAP).
        XCTAssertEqual(Darwin.kill(proc.processIdentifier, SIGTERM), 0)

        let exitDeadline = Date().addingTimeInterval(10)
        while proc.isRunning && Date() < exitDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(proc.isRunning, "Worker did not exit after SIGTERM")

        let stderrText = String(
            data: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        XCTAssertEqual(proc.terminationReason, .exit, "Worker must exit cleanly without signal trap (stderr: \(stderrText))")
        XCTAssertEqual(proc.terminationStatus, 0, "Worker must exit with code 0 after SIGTERM drain (stderr: \(stderrText))")
        XCTAssertEqual(backendServer.drainRequests.count, 1, "Worker must call /drain on SIGTERM")
        XCTAssertEqual(backendServer.drainRequests.first?.reason, "worker_shutdown")
    }

    // MARK: - 6. Ditto Review Hardening Regression Tests

    func testWorkerBlocksEnrollmentWhenOperatorConsentIsMissingOrIncomplete() async throws {
        let apiToken = "ditto_consent_gate_token"
        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-consent-1",
            relayEndpoint: "tcp://127.0.0.1:8443",
            relaySessionToken: "unused",
            queuedJobs: []
        )
        defer { backendServer.stop() }

        let leaseRoot = tempDir.appendingPathComponent("consent-leases", isDirectory: true)

        // 1. Missing consent fails before ANY backend HTTP request.
        let missingConfig = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            operatorConsent: nil,
            allowDevAttestation: true
        )
        let missingDaemon = try WorkerDaemon(config: missingConfig, logger: { _ in })
        do {
            _ = try await missingDaemon.run()
            XCTFail("Expected enrollment to fail when operatorConsent is nil")
        } catch WorkerDaemonError.operatorConsentRequired {
            // expected
        }
        XCTAssertEqual(backendServer.challengeRequests, 0, "Must block before /challenge")
        XCTAssertTrue(backendServer.enrollRequests.isEmpty, "Must block before /enroll")

        // 2. Incomplete consent (missing risk IDs) also fails before any network call.
        let partialConsent = MacComputeConsentInput(
            consentVersion: MacComputeConsentInput.currentConsentVersion,
            acknowledgedAt: "2026-12-21T22:00:00Z",
            acknowledgedRiskIds: ["separate_sidecar_bsl"]
        )
        let partialConfig = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            operatorConsent: partialConsent,
            allowDevAttestation: true
        )
        let partialDaemon = try WorkerDaemon(config: partialConfig, logger: { _ in })
        do {
            _ = try await partialDaemon.run()
            XCTFail("Expected enrollment to fail when operatorConsent is incomplete")
        } catch WorkerDaemonError.operatorConsentRequired {
            // expected
        }
        XCTAssertEqual(backendServer.challengeRequests, 0)
        XCTAssertTrue(backendServer.enrollRequests.isEmpty)

        // 3. Explicit complete consent is forwarded unchanged to backend /enroll.
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.consent.sig"
        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-consent-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "54.9.8.7",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let okBackend = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-consent-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: []
        )
        defer { okBackend.stop() }

        let explicitConsent = MacComputeConsentInput(
            consentVersion: MacComputeConsentInput.currentConsentVersion,
            acknowledgedAt: "2026-12-21T20:15:00Z",
            acknowledgedRiskIds: MacComputeConsentInput.requiredRiskIDs
        )
        let okConfig = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(okBackend.port)")!,
            apiToken: apiToken,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            operatorConsent: explicitConsent,
            allowDevAttestation: true,
            selfTestRelay: true
        )
        let okDaemon = try WorkerDaemon(config: okConfig, logger: { _ in })
        _ = try await okDaemon.run()
        XCTAssertEqual(okBackend.enrollRequests.first?.consent, explicitConsent)
    }

    func testReadFileReportsTruncatedFlagAccurately() async throws {
        let leaseRoot = tempDir.appendingPathComponent("trunc-leases", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true
        )
        let leaseId = "lease-trunc-1"
        let content = Data("0123456789ABCDEF".utf8) // 16 bytes

        _ = await executor.execute(job: makeJob(
            id: "w1",
            leaseId: leaseId,
            kind: "write_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/data.bin"),
                "dataBase64": .string(content.base64EncodedString())
            ])
        ))

        // Reading 8 bytes of a 16-byte file must set truncated: true.
        let partial = await executor.execute(job: makeJob(
            id: "r1",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/data.bin"),
                "maxBytes": .int(8)
            ])
        ))
        XCTAssertEqual(partial.status, "completed")
        if case .object(let obj) = partial.result {
            XCTAssertEqual(obj["truncated"], .bool(true))
            if case .string(let b64) = obj["dataBase64"] {
                XCTAssertEqual(Data(base64Encoded: b64), Data("01234567".utf8))
            } else {
                XCTFail("Missing dataBase64")
            }
        } else {
            XCTFail("Unexpected partial read result")
        }

        // Reading exact size (16 bytes) must set truncated: false.
        let exact = await executor.execute(job: makeJob(
            id: "r2",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/data.bin"),
                "maxBytes": .int(16)
            ])
        ))
        XCTAssertEqual(exact.status, "completed")
        if case .object(let obj) = exact.result {
            XCTAssertEqual(obj["truncated"], .bool(false))
        } else {
            XCTFail("Unexpected exact read result")
        }
    }

    func testExecReturnsPromptlyWhenBackgroundDescendantHoldsPipesOpen() async throws {
        let leaseRoot = tempDir.appendingPathComponent("descendant-leases", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true
        )
        let leaseId = "lease-desc-1"
        _ = await executor.execute(job: makeJob(
            id: "s1",
            leaseId: leaseId,
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))

        let start = Date()
        let outcome = await executor.execute(job: makeJob(
            id: "e1",
            leaseId: leaseId,
            kind: "exec",
            payload: .object([
                "leaseId": .string(leaseId),
                "argv": .array([
                    .string("/bin/sh"),
                    .string("-c"),
                    .string("printf 'parent-done\\n'; (/bin/sleep 4 &); exit 0")
                ]),
                "cwd": .string("/work"),
                "timeoutSeconds": .int(10)
            ])
        ))
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(outcome.status, "completed")
        XCTAssertLessThan(elapsed, 2.0, "handleExec must not block waiting on background descendant holding pipes open (took \(elapsed)s)")
        if case .object(let obj) = outcome.result {
            XCTAssertEqual(obj["exitCode"], .int(0))
            XCTAssertEqual(obj["stdout"], .string("parent-done\n"))
            XCTAssertEqual(obj["timedOut"], .bool(false))
        } else {
            XCTFail("Unexpected exec result: \(String(describing: outcome.result))")
        }
    }

    func testVirtualizationExecutorRejectsDuplicateStartVMForSameLease() async throws {
        let baseImg = tempDir.appendingPathComponent("base.img")
        try Data(repeating: 0, count: 4096).write(to: baseImg)
        let cloneRoot = tempDir.appendingPathComponent("vm-clones", isDirectory: true)
        let registryURL = tempDir.appendingPathComponent("vm-registry.json")

        let driver = InMemoryVMDriver(hostSupported: true, hostPhysicalCPUs: 12, hostMemoryBytes: 32 * 1_073_741_824)
        let cloneManager = APFSCloneManager(rootDirectory: cloneRoot)
        let vmManager = MacOSVMManager(
            driver: driver,
            cloneManager: cloneManager,
            registryURL: registryURL,
            maxConcurrentVMs: 2,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 12,
            hostMemoryBytes: 32 * 1_073_741_824
        )
        let executor = VirtualizationWorkerExecutor(
            maxSlots: 2,
            baseImagePath: baseImg.path,
            vmManager: vmManager
        )

        let leaseId = UUID().uuidString.lowercased()
        let first = await executor.execute(job: makeJob(
            id: "vm-1",
            leaseId: leaseId,
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId), "vcpu": .int(2), "memoryGib": .int(4)])
        ))
        XCTAssertEqual(first.status, "completed", "First start_vm failed: \(first.error ?? "")")

        let duplicate = await executor.execute(job: makeJob(
            id: "vm-2",
            leaseId: leaseId,
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId), "vcpu": .int(2), "memoryGib": .int(4)])
        ))
        XCTAssertEqual(duplicate.status, "failed", "Duplicate start_vm for same lease must be rejected")
        XCTAssertTrue(duplicate.error?.contains("already running") == true)

        let activeAfterDup = await executor.activeLeaseCount
        XCTAssertEqual(activeAfterDup, 1)
        let allVMsBeforeStop = await vmManager.listVMs()
        XCTAssertEqual(allVMsBeforeStop.count, 1, "Must not create an orphaned second VM")

        let stop = await executor.execute(job: makeJob(
            id: "vm-stop",
            leaseId: leaseId,
            kind: "stop_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))
        XCTAssertEqual(stop.status, "completed")
        let allVMsAfterStop = await vmManager.listVMs()
        XCTAssertEqual(allVMsAfterStop.count, 0, "Stopping the lease must leave zero VMs behind")
    }

    func testRelayRenewalFailureBacksOffInsteadOfHammeringEveryPoll() async throws {
        let apiToken = "ditto_renew_backoff_token"
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.renew.sig"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-renew-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "54.5.6.7",
            forwardedFrames: 0,
            droppedFrames: 0
        ))

        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-renew-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: [],
            egressSessionScriptedStatuses: [200, 503, 503, 503, 503]
        )
        defer { backendServer.stop() }

        let leaseRoot = tempDir.appendingPathComponent("renew-leases", isDirectory: true)
        let readyFile = tempDir.appendingPathComponent("renew-ready.json")
        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            pollIntervalMs: 30,
            heartbeatIntervalSec: 60,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true,
            readyFilePath: readyFile.path
        )

        let daemon = try WorkerDaemon(config: config, logger: { _ in })
        let runTask = Task { try await daemon.run() }

        // Wait until initial relay auth succeeds and ready file is written.
        let readyDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyFile.path) && Date() < readyDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path))

        // Kill the relay server so the bridge disconnects and triggers renewal, which will get 503.
        relayServer.stop()
        // Wait 450ms (~15 poll intervals at 30ms). With 1s renewal backoff, /egress-session must
        // only be called at most once for the failed renewal (total <= 2 including initial bootstrap).
        try await Task.sleep(nanoseconds: 450_000_000)

        await daemon.requestStop()
        _ = try await runTask.value

        XCTAssertLessThanOrEqual(
            backendServer.egressSessionRequests,
            2,
            "Failed relay renewal must back off instead of retrying every 30ms poll interval (got \(backendServer.egressSessionRequests) calls)"
        )
    }

    func testWorkerSandboxProfileScopesLoopbackBackendToExactPortOnly() throws {
        let leaseRoot = tempDir.appendingPathComponent("loopback-sb-leases", isDirectory: true)
        let command = try WorkerCommand.parse([
            "--backend-url", "http://127.0.0.1:50071",
            "--egress-relay", "3.93.179.37:8443",
            "--lease-root", leaseRoot.path,
            "--sandbox",
            "--accept-compute-risks"
        ], environment: ["DITTO_API_TOKEN": "ditto_sb_test_token"]).get()

        let sandboxConfig = command.makeSandboxConfig(workerBinaryPath: nil)
        XCTAssertFalse(
            sandboxConfig.allowLoopbackIPC,
            "Worker sandbox must NEVER open wildcard loopback IPC even when backend is on 127.0.0.1"
        )

        let profile = try WorkerSandbox.generateSeatbeltProfile(config: sandboxConfig)
        XCTAssertTrue(
            profile.contains(#"(remote tcp "localhost:50071")"#),
            "Seatbelt profile must allow the exact loopback backend port 50071:\n\(profile)"
        )
        XCTAssertFalse(
            profile.contains("localhost:*"),
            "Seatbelt profile must NOT contain wildcard localhost:* rule:\n\(profile)"
        )
    }

    func testPinnedLeaseFileOpenBlocksParentSymlinkRaceOnWriteAndRead() async throws {
        let leaseRoot = tempDir.appendingPathComponent("pinned-leases", isDirectory: true)
        let outsideDir = tempDir.appendingPathComponent("outside-secret-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        let sentinel = "OUTSIDE_SECRET_DO_NOT_TOUCH"
        try sentinel.write(to: outsideSecret, atomically: true, encoding: .utf8)

        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: false
        )
        let leaseId = "lease-pinned-1"
        _ = await executor.execute(job: makeJob(
            id: "s1",
            leaseId: leaseId,
            kind: "start_vm",
            payload: .object(["leaseId": .string(leaseId)])
        ))

        let workDir = try await executor.leaseWorkDirectory(for: leaseId)
        let subPath = (workDir as NSString).appendingPathComponent("sub")

        // 1. Static intermediate parent symlink must be rejected for both write_file and read_file.
        try FileManager.default.createSymbolicLink(atPath: subPath, withDestinationPath: outsideDir.path)

        let staticWrite = await executor.execute(job: makeJob(
            id: "w-static",
            leaseId: leaseId,
            kind: "write_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/sub/secret.txt"),
                "dataBase64": .string(Data("pwned".utf8).base64EncodedString())
            ])
        ))
        XCTAssertEqual(staticWrite.status, "failed", "write_file through parent symlink must fail")

        let staticRead = await executor.execute(job: makeJob(
            id: "r-static",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/sub/secret.txt")
            ])
        ))
        XCTAssertEqual(staticRead.status, "failed", "read_file through parent symlink must fail")
        XCTAssertEqual(try String(contentsOf: outsideSecret, encoding: .utf8), sentinel)

        // 2. Concurrent race: aggressively toggle `sub` between a real directory and a symlink
        // to `outsideDir` while issuing repeated write_file and read_file calls.
        try FileManager.default.removeItem(atPath: subPath)
        final class RaceStopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var stopped = false
            var isStopped: Bool { lock.withLock { stopped } }
            func stop() { lock.withLock { stopped = true } }
        }
        let stopFlag = RaceStopFlag()
        let outsidePath = outsideDir.path
        let raceTask = Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var toggle = false
            while !stopFlag.isStopped {
                let altPath = subPath + ".alt"
                try? fm.removeItem(atPath: altPath)
                if toggle {
                    try? fm.createSymbolicLink(atPath: altPath, withDestinationPath: outsidePath)
                } else {
                    try? fm.createDirectory(atPath: altPath, withIntermediateDirectories: true)
                }
                _ = Darwin.unlink(subPath)
                _ = Darwin.rmdir(subPath)
                _ = Darwin.rename(altPath, subPath)
                toggle.toggle()
            }
        }

        let benignPayload = Data("inside-only".utf8).base64EncodedString()
        for i in 0..<40 {
            _ = await executor.execute(job: makeJob(
                id: "w-race-\(i)",
                leaseId: leaseId,
                kind: "write_file",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "path": .string("/work/sub/secret.txt"),
                    "dataBase64": .string(benignPayload)
                ])
            ))
            let readOutcome = await executor.execute(job: makeJob(
                id: "r-race-\(i)",
                leaseId: leaseId,
                kind: "read_file",
                payload: .object([
                    "leaseId": .string(leaseId),
                    "path": .string("/work/sub/secret.txt")
                ])
            ))
            if case .object(let obj) = readOutcome.result,
               case .string(let b64) = obj["dataBase64"],
               let decoded = Data(base64Encoded: b64) {
                XCTAssertNotEqual(
                    String(decoding: decoded, as: UTF8.self),
                    sentinel,
                    "read_file must NEVER leak out-of-jail file contents during parent symlink race"
                )
            }
        }

        stopFlag.stop()
        await raceTask.value

        XCTAssertEqual(
            try String(contentsOf: outsideSecret, encoding: .utf8),
            sentinel,
            "write_file must NEVER overwrite out-of-jail file during parent symlink race"
        )
    }

    func testReadFileForUnseenLeaseIsTrackedAndRemovedByCleanup() async throws {
        let leaseRoot = tempDir.appendingPathComponent("read-cleanup-leases", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: leaseRoot.path,
            maxSlots: 2,
            enforceSeatbeltOnExec: false
        )
        let leaseId = "lease-read-unseen-1"
        let baseDir = try await executor.leaseBaseDirectory(for: leaseId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: baseDir))

        let outcome = await executor.execute(job: makeJob(
            id: "r-unseen",
            leaseId: leaseId,
            kind: "read_file",
            payload: .object([
                "leaseId": .string(leaseId),
                "path": .string("/work/missing.txt")
            ])
        ))
        XCTAssertEqual(outcome.status, "completed")
        if case .object(let obj) = outcome.result {
            XCTAssertEqual(obj["notFound"], .bool(true))
        } else {
            XCTFail("Expected notFound response")
        }

        let activeCountBefore = await executor.activeLeaseCount
        XCTAssertEqual(activeCountBefore, 1, "Read-touched unseen lease must be tracked in activeLeases")
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseDir))

        await executor.cleanupAllLeases()
        let activeCountAfter = await executor.activeLeaseCount
        XCTAssertEqual(activeCountAfter, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: baseDir),
            "cleanupAllLeases must remove directories created by read_file for unseen leases"
        )
    }

    func testHeartbeatFailuresBackOffAcrossCompletedJobs() async throws {
        let apiToken = "ditto_hb_backoff_token"
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.hb.sig"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-hb-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "54.6.7.8",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let jobs: [MacComputeJobView] = (1...5).map { idx in
            makeJob(
                id: "hb-job-\(idx)",
                leaseId: "lease-hb-1",
                nodeId: "node-hb-1",
                kind: "write_file",
                payload: .object([
                    "leaseId": .string("lease-hb-1"),
                    "path": .string("/work/file-\(idx).txt"),
                    "dataBase64": .string(Data("ok-\(idx)".utf8).base64EncodedString())
                ])
            )
        }

        // First heartbeat (activation after enroll) succeeds; all subsequent heartbeats return 503.
        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-hb-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: jobs,
            heartbeatScriptedStatuses: [200, 503, 503, 503, 503, 503, 503, 503, 503]
        )
        defer { backendServer.stop() }

        let leaseRoot = tempDir.appendingPathComponent("hb-backoff-leases", isDirectory: true)
        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            pollIntervalMs: 30,
            heartbeatIntervalSec: 1,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true
        )

        let daemon = try WorkerDaemon(config: config, logger: { _ in })
        let runTask = Task { try await daemon.run() }

        let deadline = Date().addingTimeInterval(5)
        while backendServer.completedJobs.count < 5 && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        await daemon.requestStop()
        _ = try await runTask.value

        XCTAssertEqual(backendServer.completedJobs.count, 5, "All 5 jobs should still complete while heartbeats fail")
        // Expected heartbeat attempts: 1 activation + 1 initial post-relay failure (enters 1s backoff).
        // Must NOT fire an additional heartbeat per completed job (which would be >= 6).
        XCTAssertLessThanOrEqual(
            backendServer.heartbeatAttempts,
            3,
            "Failed heartbeats must back off instead of retrying on every completed job (got \(backendServer.heartbeatAttempts))"
        )
    }

    func testLongRunningJobDoesNotBlockHeartbeatsOrRelayRenewal() async throws {
        actor BlockingExecutor: WorkerJobExecuting {
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var hasStarted = false
            private var hasReleased = false
            private var executedCount = 0

            var activeLeaseCount: Int { hasStarted && !hasReleased ? 1 : 0 }
            var totalExecuted: Int { executedCount }

            func waitUntilJobStarted() async {
                if hasStarted { return }
                await withCheckedContinuation { cont in
                    startedContinuation = cont
                }
            }

            func releaseJob() {
                hasReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }

            func execute(job: MacComputeJobView) async -> WorkerJobOutcome {
                executedCount += 1
                hasStarted = true
                startedContinuation?.resume()
                startedContinuation = nil
                if !hasReleased {
                    await withCheckedContinuation { cont in
                        releaseContinuation = cont
                    }
                }
                return .completed(.object(["ok": .bool(true)]))
            }

            func cleanupAllLeases() async {}
        }

        let apiToken = "ditto_longjob_token"
        let relayJWT = "eyJhbGciOiJIUzI1NiJ9.longjob.sig"

        let relayServer = try MockLoopbackRelayServer(mode: .accept(
            expectedToken: relayJWT,
            nodeId: "node-longjob-1",
            expiresAt: Int64(Date().timeIntervalSince1970) + 600,
            egressIp: "54.7.8.9",
            forwardedFrames: 0,
            droppedFrames: 0
        ))
        defer { relayServer.stop() }

        let blockingJob = makeJob(
            id: "long-job-1",
            leaseId: "lease-long-1",
            nodeId: "node-longjob-1",
            kind: "exec",
            payload: .object(["leaseId": .string("lease-long-1"), "argv": .array([.string("/bin/sleep"), .string("10")])])
        )

        // Short 2s relay session TTL -> renewAt = now + 1s, and heartbeatIntervalSec = 1s.
        let backendServer = try MockLoopbackBackendServer(
            expectedToken: apiToken,
            assignedNodeId: "node-longjob-1",
            relayEndpoint: "tcp://127.0.0.1:\(relayServer.port)",
            relaySessionToken: relayJWT,
            queuedJobs: [blockingJob],
            egressSessionTTLSeconds: 2
        )
        defer { backendServer.stop() }

        let blockingExecutor = BlockingExecutor()
        let leaseRoot = tempDir.appendingPathComponent("longjob-leases", isDirectory: true)
        let config = WorkerDaemonConfig(
            backendURL: URL(string: "http://127.0.0.1:\(backendServer.port)")!,
            apiToken: apiToken,
            driver: .sandboxedWorkspace,
            leaseRoot: leaseRoot.path,
            pollIntervalMs: 50,
            heartbeatIntervalSec: 1,
            operatorConsent: MacComputeConsentInput.standard(),
            allowDevAttestation: true
        )

        let daemon = try WorkerDaemon(config: config, executor: blockingExecutor, logger: { _ in })
        let runTask = Task { try await daemon.run() }

        await blockingExecutor.waitUntilJobStarted()
        let heartbeatsAtStart = backendServer.heartbeatRequests.count
        let renewalsAtStart = backendServer.egressSessionRequests

        // Keep the job blocked until BOTH a heartbeat and a relay renewal occur mid-execution.
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if backendServer.heartbeatRequests.count > heartbeatsAtStart &&
                backendServer.egressSessionRequests > renewalsAtStart {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let heartbeatsDuringJob = backendServer.heartbeatRequests.count
        let renewalsDuringJob = backendServer.egressSessionRequests
        XCTAssertGreaterThan(
            heartbeatsDuringJob,
            heartbeatsAtStart,
            "Periodic heartbeat must fire while a long-running job is still executing"
        )
        XCTAssertGreaterThan(
            renewalsDuringJob,
            renewalsAtStart,
            "Expiring egress relay session must renew while a long-running job is still executing"
        )
        XCTAssertEqual(backendServer.completedJobs.count, 0, "Job must still be blocked during assertions")

        await blockingExecutor.releaseJob()
        let completeDeadline = Date().addingTimeInterval(3.0)
        while backendServer.completedJobs.count < 1 && Date() < completeDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        await daemon.requestStop()
        _ = try await runTask.value

        XCTAssertEqual(backendServer.completedJobs.count, 1, "Long-running job must be reported complete exactly once")
        let executedCount = await blockingExecutor.totalExecuted
        XCTAssertEqual(executedCount, 1)
    }

    func testChildSignalForwarderBuffersPreSpawnSignalsAndFlushesOnAttach() {
        final class RecordedSignals: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(pid_t, Int32)] = []
            func append(_ pid: pid_t, _ sig: Int32) { lock.withLock { items.append((pid, sig)) } }
            var all: [(pid_t, Int32)] { lock.withLock { items } }
        }

        let recorded = RecordedSignals()
        let forwarder = CLIHandler.ChildSignalForwarder { pid, sig in
            recorded.append(pid, sig)
        }

        // Signal arrives before child PID is known -> must be buffered, not dropped.
        forwarder.handleSignal(SIGTERM)
        forwarder.handleSignal(SIGTERM) // duplicate pending signal coalesced
        XCTAssertTrue(recorded.all.isEmpty, "Signal must not be delivered before child PID is attached")

        // Attaching child PID immediately flushes the buffered signal.
        forwarder.attachChild(pid: 4242)
        XCTAssertEqual(recorded.all.count, 1)
        XCTAssertEqual(recorded.all[0].0, 4242)
        XCTAssertEqual(recorded.all[0].1, SIGTERM)

        // Subsequent signals forward immediately.
        forwarder.handleSignal(SIGINT)
        XCTAssertEqual(recorded.all.count, 2)
        XCTAssertEqual(recorded.all[1].0, 4242)
        XCTAssertEqual(recorded.all[1].1, SIGINT)
    }

    @MainActor
    func testHandleWorkerScrubsAPITokenWhenSandboxSetupFails() async {
        let leaseRoot = tempDir.appendingPathComponent("scrub-fail-leases", isDirectory: true)
        setenv("DITTO_API_TOKEN", "ditto_must_be_scrubbed_on_sandbox_error", 1)
        defer { _ = unsetenv("DITTO_API_TOKEN") }

        CLIHandler.exitCode = 0
        let handled = await CLIHandler.handle(arguments: [
            "mac-runner",
            "worker",
            "--backend-url", "http://127.0.0.1:50071",
            "--lease-root", leaseRoot.path,
            "--sandbox",
            "--ready-file", "/Users/forbidden-home/ready.json",
            "--accept-compute-risks"
        ])

        XCTAssertTrue(handled)
        XCTAssertEqual(CLIHandler.exitCode, 1, "Invalid --ready-file under /Users must fail sandbox setup")
        XCTAssertNil(
            getenv("DITTO_API_TOKEN"),
            "DITTO_API_TOKEN must be scrubbed from environment even when sandbox setup fails before process.run()"
        )
    }

    // MARK: - Helpers

    private func makeJob(
        id: String,
        leaseId: String,
        nodeId: String = "node-1",
        kind: String,
        payload: WorkerJSONValue
    ) -> MacComputeJobView {
        MacComputeJobView(
            id: id,
            leaseId: leaseId,
            nodeId: nodeId,
            kind: kind,
            state: "claimed",
            payload: payload
        )
    }
}

// MARK: - Real Loopback POSIX TCP Relay Mock Server

private final class MockLoopbackRelayServer: @unchecked Sendable {
    enum Mode: Sendable {
        case accept(
            expectedToken: String,
            nodeId: String,
            expiresAt: Int64,
            egressIp: String,
            forwardedFrames: UInt64,
            droppedFrames: UInt64
        )
        case rejectAuthError(String)
        case closeImmediately
        case sendRawFrame(Data)
    }

    let port: UInt16
    private let listenFD: Int32
    private let mode: Mode
    private let lock = NSLock()
    private var stopped = false
    private let queue = DispatchQueue(label: "test.mock-relay-server", attributes: .concurrent)

    init(mode: Mode) throws {
        self.mode = mode
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(.EIO)
        }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        startAcceptLoop()
    }

    private func startAcceptLoop() {
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(self.listenFD, $0, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if self.isStopped { break }
                    continue
                }
                var noSig: Int32 = 1
                _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                self.queue.async {
                    self.handleClient(clientFD)
                }
            }
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    deinit {
        stop()
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }

        guard let firstFrame = Self.readFrame(fd) else { return }

        switch mode {
        case .closeImmediately:
            return

        case .sendRawFrame(let raw):
            _ = Self.writeFrame(fd, raw)
            return

        case .rejectAuthError(let reason):
            let payload: [String: Any] = ["type": "auth_error", "error": reason]
            if let data = try? JSONSerialization.data(withJSONObject: payload) {
                _ = Self.writeFrame(fd, data)
            }
            return

        case .accept(let expectedToken, let nodeId, let expiresAt, let egressIp, let fwd, let drop):
            guard let json = try? JSONSerialization.jsonObject(with: firstFrame) as? [String: Any],
                  (json["type"] as? String) == "auth",
                  (json["sessionToken"] as? String) == expectedToken else {
                let err: [String: Any] = ["type": "auth_error", "error": "invalid token"]
                if let data = try? JSONSerialization.data(withJSONObject: err) {
                    _ = Self.writeFrame(fd, data)
                }
                return
            }

            let okResp: [String: Any] = [
                "type": "auth_ok",
                "nodeId": nodeId,
                "expiresAt": expiresAt,
                "egressIp": egressIp
            ]
            guard let okData = try? JSONSerialization.data(withJSONObject: okResp),
                  Self.writeFrame(fd, okData) else {
                return
            }

            // Authenticated session loop: respond to JSON ping with pong, echo raw frames.
            while let frame = Self.readFrame(fd) {
                if let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
                   (obj["type"] as? String) == "ping" {
                    let pong: [String: Any] = [
                        "type": "pong",
                        "nodeId": nodeId,
                        "forwardedFrames": fwd,
                        "droppedFrames": drop,
                        "egressIp": egressIp
                    ]
                    guard let pongData = try? JSONSerialization.data(withJSONObject: pong),
                          Self.writeFrame(fd, pongData) else {
                        return
                    }
                } else {
                    guard Self.writeFrame(fd, frame) else { return }
                }
            }
        }
    }

    private static func readFrame(_ fd: Int32) -> Data? {
        var hdr = [UInt8](repeating: 0, count: 4)
        guard readExact(fd, &hdr, 4) else { return nil }
        let len = (Int(hdr[0]) << 24) | (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
        guard len >= 1, len <= 65_536 else { return nil }
        var body = [UInt8](repeating: 0, count: len)
        guard readExact(fd, &body, len) else { return nil }
        return Data(body)
    }

    private static func writeFrame(_ fd: Int32, _ data: Data) -> Bool {
        var hdr = UInt32(data.count).bigEndian
        var out = Data(bytes: &hdr, count: 4)
        out.append(data)
        return out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func readExact(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        var total = 0
        return buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while total < count {
                let n = Darwin.read(fd, base.advanced(by: total), count - total)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                total += n
            }
            return true
        }
    }
}

// MARK: - Real Loopback HTTP/1.1 Mock Backend Server (`/api/v5/mac-compute/*`)

private final class MockLoopbackBackendServer: @unchecked Sendable {
    struct CompletedJobRecord: Sendable {
        let jobId: String
        let request: MacComputeCompleteJobRequest
    }

    let port: UInt16
    let issuedChallenge = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    private let expectedToken: String
    private let assignedNodeId: String
    private let relayEndpoint: String
    private let relaySessionToken: String
    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private let queue = DispatchQueue(label: "test.mock-backend-server", attributes: .concurrent)

    private var _queuedJobs: [MacComputeJobView]
    private var _pollScriptedStatuses: [Int]
    private var _completeScriptedStatuses: [Int]
    private var _egressSessionScriptedStatuses: [Int]
    private var _heartbeatScriptedStatuses: [Int]
    private let egressSessionTTLSeconds: Int
    private var _challengeRequests = 0
    private var _enrollRequests: [MacComputeEnrollRequest] = []
    private var _heartbeatAttempts = 0
    private var _heartbeatRequests: [MacComputeHeartbeatRequest] = []
    private var _egressSessionRequests = 0
    private var _pollRequests = 0
    private var _pollTimestamps: [Date] = []
    private var _completeAttempts = 0
    private var _completedJobs: [CompletedJobRecord] = []
    private var _drainRequests: [MacComputeDrainRequest] = []
    private var _unauthorizedRequests = 0

    var challengeRequests: Int { lock.withLock { _challengeRequests } }
    var enrollRequests: [MacComputeEnrollRequest] { lock.withLock { _enrollRequests } }
    var heartbeatAttempts: Int { lock.withLock { _heartbeatAttempts } }
    var heartbeatRequests: [MacComputeHeartbeatRequest] { lock.withLock { _heartbeatRequests } }
    var egressSessionRequests: Int { lock.withLock { _egressSessionRequests } }
    var pollRequests: Int { lock.withLock { _pollRequests } }
    var pollTimestamps: [Date] { lock.withLock { _pollTimestamps } }
    var completeAttempts: Int { lock.withLock { _completeAttempts } }
    var completedJobs: [CompletedJobRecord] { lock.withLock { _completedJobs } }
    var drainRequests: [MacComputeDrainRequest] { lock.withLock { _drainRequests } }
    var unauthorizedRequests: Int { lock.withLock { _unauthorizedRequests } }

    init(
        expectedToken: String,
        assignedNodeId: String,
        relayEndpoint: String,
        relaySessionToken: String,
        queuedJobs: [MacComputeJobView],
        pollScriptedStatuses: [Int] = [],
        completeScriptedStatuses: [Int] = [],
        egressSessionScriptedStatuses: [Int] = [],
        heartbeatScriptedStatuses: [Int] = [],
        egressSessionTTLSeconds: Int = 900
    ) throws {
        self.expectedToken = expectedToken
        self.assignedNodeId = assignedNodeId
        self.relayEndpoint = relayEndpoint
        self.relaySessionToken = relaySessionToken
        self._queuedJobs = queuedJobs
        self._pollScriptedStatuses = pollScriptedStatuses
        self._completeScriptedStatuses = completeScriptedStatuses
        self._egressSessionScriptedStatuses = egressSessionScriptedStatuses
        self._heartbeatScriptedStatuses = heartbeatScriptedStatuses
        self.egressSessionTTLSeconds = egressSessionTTLSeconds

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)
        startAcceptLoop()
    }

    private func startAcceptLoop() {
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(self.listenFD, $0, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if self.lock.withLock({ self.stopped }) { break }
                    continue
                }
                var noSig: Int32 = 1
                _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                self.queue.async {
                    self.handleHTTP(clientFD)
                }
            }
        }
    }

    func stop() {
        let already = lock.withLock { () -> Bool in
            if stopped { return true }
            stopped = true
            return false
        }
        if !already {
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    deinit {
        stop()
    }

    private func handleHTTP(_ fd: Int32) {
        defer { Darwin.close(fd) }
        guard let req = readHTTPRequest(fd) else { return }

        let authHeader = req.headers["authorization"] ?? ""
        guard authHeader == "Bearer \(expectedToken)" else {
            lock.withLock { _unauthorizedRequests += 1 }
            writeHTTPResponse(fd, status: 401, json: #"{"error":"unauthorized"}"#)
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        switch req.path {
        case "/api/v5/mac-compute/challenge":
            lock.withLock { _challengeRequests += 1 }
            let iso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(300))
            writeHTTPResponse(fd, status: 200, json: #"{"challenge":"\#(issuedChallenge)","expiresAt":"\#(iso)","ttlSeconds":300}"#)

        case "/api/v5/mac-compute/enroll":
            if let enrollReq = try? decoder.decode(MacComputeEnrollRequest.self, from: req.body) {
                lock.withLock { _enrollRequests.append(enrollReq) }
                let resp = MacComputeEnrollResponse(
                    node: MacComputeNodeView(
                        id: assignedNodeId,
                        status: "registered",
                        accessPolicy: enrollReq.accessPolicy,
                        egressPolicy: enrollReq.egressPolicy,
                        tier2Eligible: true
                    )
                )
                if let data = try? encoder.encode(resp) {
                    writeHTTPResponse(fd, status: 200, body: data)
                    return
                }
            }
            writeHTTPResponse(fd, status: 400, json: #"{"error":"bad enroll payload"}"#)

        case "/api/v5/mac-compute/heartbeat":
            let scriptedError: Int? = lock.withLock {
                _heartbeatAttempts += 1
                if !_heartbeatScriptedStatuses.isEmpty {
                    let status = _heartbeatScriptedStatuses.removeFirst()
                    if status != 200 { return status }
                }
                return nil
            }
            if let errorStatus = scriptedError {
                writeHTTPResponse(fd, status: errorStatus, json: #"{"error":"heartbeat unavailable"}"#)
                return
            }
            if let hb = try? decoder.decode(MacComputeHeartbeatRequest.self, from: req.body) {
                lock.withLock { _heartbeatRequests.append(hb) }
                writeHTTPResponse(fd, status: 200, json: #"{"ok":true}"#)
            } else {
                writeHTTPResponse(fd, status: 400, json: #"{"error":"bad heartbeat"}"#)
            }

        case "/api/v5/mac-compute/nodes/\(assignedNodeId)/egress-session":
            let scriptedError: Int? = lock.withLock {
                _egressSessionRequests += 1
                if !_egressSessionScriptedStatuses.isEmpty {
                    let status = _egressSessionScriptedStatuses.removeFirst()
                    if status != 200 { return status }
                }
                return nil
            }
            if let errorStatus = scriptedError {
                writeHTTPResponse(fd, status: errorStatus, json: #"{"error":"relay session unavailable"}"#)
                return
            }
            let exp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(TimeInterval(egressSessionTTLSeconds)))
            let resp = MacComputeEgressSessionResponse(
                nodeId: assignedNodeId,
                relayEndpoint: relayEndpoint,
                sessionToken: relaySessionToken,
                expiresAt: exp,
                ttlSeconds: egressSessionTTLSeconds,
                blockedCidrs: ["10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16"],
                blockedPorts: [25, 465, 587, 5353]
            )
            if let data = try? encoder.encode(resp) {
                writeHTTPResponse(fd, status: 200, body: data)
            }

        case "/api/v5/mac-compute/nodes/\(assignedNodeId)/jobs/poll":
            let pollAction: (Int?, MacComputeJobView?) = lock.withLock {
                _pollRequests += 1
                _pollTimestamps.append(Date())
                if !_pollScriptedStatuses.isEmpty {
                    let status = _pollScriptedStatuses.removeFirst()
                    if status != 200 {
                        return (status, nil)
                    }
                }
                if _queuedJobs.isEmpty { return (nil, nil) }
                return (nil, _queuedJobs.removeFirst())
            }
            if let errorStatus = pollAction.0 {
                writeHTTPResponse(fd, status: errorStatus, json: #"{"error":"rate limited"}"#)
                return
            }
            let resp = MacComputePollResponse(job: pollAction.1)
            if let data = try? encoder.encode(resp) {
                writeHTTPResponse(fd, status: 200, body: data)
            }

        case "/api/v5/mac-compute/nodes/\(assignedNodeId)/drain":
            let drainReq = (try? decoder.decode(MacComputeDrainRequest.self, from: req.body))
                ?? MacComputeDrainRequest(reason: "")
            lock.withLock { _drainRequests.append(drainReq) }
            writeHTTPResponse(fd, status: 200, json: #"{"reason":"\#(drainReq.reason)","activeLeaseIds":[],"activeVmIds":[]}"#)

        default:
            let prefix = "/api/v5/mac-compute/nodes/\(assignedNodeId)/jobs/"
            if req.path.hasPrefix(prefix), req.path.hasSuffix("/complete") {
                let jobId = String(req.path.dropFirst(prefix.count).dropLast("/complete".count))
                let scriptedError: Int? = lock.withLock {
                    _completeAttempts += 1
                    if !_completeScriptedStatuses.isEmpty {
                        let status = _completeScriptedStatuses.removeFirst()
                        if status != 200 { return status }
                    }
                    return nil
                }
                if let errorStatus = scriptedError {
                    writeHTTPResponse(fd, status: errorStatus, json: #"{"error":"transient error"}"#)
                    return
                }
                if let complete = try? decoder.decode(MacComputeCompleteJobRequest.self, from: req.body) {
                    lock.withLock { _completedJobs.append(CompletedJobRecord(jobId: jobId, request: complete)) }
                    writeHTTPResponse(fd, status: 200, json: #"{"ok":true}"#)
                    return
                }
            }
            writeHTTPResponse(fd, status: 404, json: #"{"error":"not found"}"#)
        }
    }

    private struct ParsedHTTP {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func readHTTPRequest(_ fd: Int32) -> ParsedHTTP? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var headerEndRange: Range<Data.Index>?

        while headerEndRange == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: separator)
            if buffer.count > 1024 * 1024 { return nil }
        }

        guard let range = headerEndRange else { return nil }
        let headerData = buffer[..<range.lowerBound]
        var body = Data(buffer[range.upperBound...])

        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < contentLength {
            let n = Darwin.read(fd, &chunk, min(chunk.count, contentLength - body.count))
            if n <= 0 { break }
            body.append(chunk, count: n)
        }

        return ParsedHTTP(
            method: String(parts[0]),
            path: String(parts[1]),
            headers: headers,
            body: body
        )
    }

    private func writeHTTPResponse(_ fd: Int32, status: Int, json: String) {
        writeHTTPResponse(fd, status: status, body: Data(json.utf8))
    }

    private func writeHTTPResponse(_ fd: Int32, status: Int, body: Data) {
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }
}
