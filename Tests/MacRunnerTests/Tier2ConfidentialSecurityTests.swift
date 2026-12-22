import CryptoKit
import Foundation
import XCTest
@testable import MacRunner

final class Tier2ConfidentialSecurityTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-tier2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        baseImageURL = tempDir.appendingPathComponent("base-macos.img")
        try Data(repeating: 0xAB, count: 4096).write(to: baseImageURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    private func makeHealthyPosture(
        sipRawConfig: UInt32 = 0,
        sipEnabled: Bool = true,
        ssvAuthRoot: Bool = true,
        ssvSealedRoot: Bool = true,
        bootSecurity: BootSecurityPolicy = .fullSecurity,
        sigValid: Bool = true,
        hardenedRuntime: Bool = true,
        hasGetTaskAllow: Bool = false,
        isAdHoc: Bool = false,
        teamID: String? = "TEAM123456",
        binarySHA256: String? = "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567",
        debuggerAttached: Bool = false,
        mdmEnrolled: Bool = true,
        mdmADESupervised: Bool = true,
        mdmCertValid: Bool = true,
        seKeyBacked: Bool = true,
        vmLockdownCompliant: Bool = true
    ) -> HostSecurityPosture {
        HostSecurityPosture.build(
            sip: SIPStatus(
                isEnabled: sipEnabled,
                rawConfig: sipRawConfig,
                relaxedFlags: SIPStatus.decodeRelaxedFlags(sipRawConfig),
                csrutilOutput: sipEnabled ? "System Integrity Protection status: enabled." : "System Integrity Protection status: disabled.",
                source: "csr_get_active_config+csrutil"
            ),
            ssv: SSVStatus(
                authenticatedRootEnabled: ssvAuthRoot,
                rootMountedFromSealedSnapshot: ssvSealedRoot,
                rootMountSource: "/dev/disk3s1s1",
                statusOutput: ssvAuthRoot ? "Authenticated Root status: enabled" : "Authenticated Root status: disabled"
            ),
            bootSecurity: bootSecurity,
            bootSecuritySource: "IODeviceTree:/chosen",
            codeSignature: CodeSignaturePosture(
                isValid: sigValid,
                isHardenedRuntime: hardenedRuntime,
                hasGetTaskAllow: hasGetTaskAllow,
                isAdHocSigned: isAdHoc,
                teamIdentifier: teamID,
                signingIdentifier: "com.omniaura.mac-runner",
                binarySHA256: binarySHA256,
                executablePath: "/usr/local/bin/mac-runner",
                validationError: sigValid ? nil : "invalid signature"
            ),
            debuggerAttached: debuggerAttached,
            denyAttachResult: .enforced,
            mdm: MDMPosture(
                isEnrolled: mdmEnrolled,
                isADESupervised: mdmADESupervised,
                recoveryLockEnabled: true,
                enrollmentOutput: mdmEnrolled ? "Enrolled via DEP: Yes\nMDM enrollment: Yes" : "Enrolled via DEP: No\nMDM enrollment: No",
                attestationCertificateChainValid: mdmCertValid,
                attestationSubjectCommonName: mdmCertValid ? "Apple Enterprise Attestation" : nil,
                attestationLeafSHA256: mdmCertValid ? "abcd1234" : nil,
                attestationError: nil
            ),
            secureEnclaveAvailable: true,
            secureEnclaveKeyBacked: seKeyBacked,
            vmLockdownCompliant: vmLockdownCompliant,
            expectedTeamID: teamID
        )
    }

    private func makeSignedReport(
        posture: HostSecurityPosture,
        challenge: String = "challenge-xyz",
        keyBackingOverride: AttestationKeyBacking? = nil,
        devOverride: Bool = false,
        timestamp: Date = Date()
    ) throws -> AttestationReport {
        let key = P256.Signing.PrivateKey()
        let pub = key.publicKey
        let pubData = pub.x963Representation
        let nodeHex = SHA256.hash(data: pubData).prefix(16).map { String(format: "%02x", $0) }.joined()
        let nodeId = "node-\(nodeHex)"
        let caps = HardwareProbeService.collectCapabilities()

        let payload = AttestationPayload(
            schemaVersion: AttestationPayload.currentSchemaVersion,
            nodeId: nodeId,
            timestamp: timestamp,
            challengeNonce: challenge,
            hardwareFingerprint: caps.hardwareFingerprint,
            capabilitiesDigest: try caps.canonicalDigest(),
            benchmarkDigest: nil,
            keyBacking: keyBackingOverride ?? (posture.secureEnclaveKeyBacked ? .secureEnclave : .softwareFallback),
            securityTier: posture.highestEligibleTier,
            tier2Eligible: posture.tier2Eligible,
            runnerBinarySHA256: posture.codeSignature.binarySHA256,
            blockingReasons: posture.blockingReasons,
            hostSecurityPosture: posture,
            devOverride: devOverride
        )
        let data = try payload.canonicalJSONData()
        let sig = try key.signature(for: data).derRepresentation.base64EncodedString()
        return AttestationReport(
            payload: payload,
            publicKeyPEM: pub.pemRepresentation,
            publicKeyBase64: pubData.base64EncodedString(),
            signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
            signatureBase64: sig
        )
    }

    // MARK: - 1. Host Integrity & Policy Gate Tests

    func testHostSecurityPostureGatesEnforceFailClosedTier2AndStrictMDM() {
        let healthy = makeHealthyPosture()
        XCTAssertTrue(healthy.tier2Eligible)
        XCTAssertTrue(healthy.tier2StrictMDMEligible)
        XCTAssertEqual(healthy.highestEligibleTier, .tier2StrictMDM)
        XCTAssertTrue(healthy.blockingReasons.isEmpty)

        // Relaxed SIP bit fails closed with decoded CSR flag
        let relaxedSIP = makeHealthyPosture(sipRawConfig: 0x0005, sipEnabled: false)
        XCTAssertFalse(relaxedSIP.tier2Eligible)
        XCTAssertTrue(relaxedSIP.blockingReasons.contains { $0.contains("CSR_ALLOW_UNTRUSTED_KEXTS") && $0.contains("CSR_ALLOW_TASK_FOR_PID") })

        // Unsealed SSV fails closed
        let unsealedSSV = makeHealthyPosture(ssvAuthRoot: false, ssvSealedRoot: false)
        XCTAssertFalse(unsealedSSV.tier2Eligible)
        XCTAssertTrue(unsealedSSV.blockingReasons.contains("ssv-authenticated-root-disabled"))
        XCTAssertTrue(unsealedSSV.blockingReasons.contains("ssv-root-not-sealed-snapshot"))

        // Downgraded boot security fails closed
        let reducedBoot = makeHealthyPosture(bootSecurity: .reducedSecurity)
        XCTAssertFalse(reducedBoot.tier2Eligible)
        XCTAssertTrue(reducedBoot.blockingReasons.contains("boot-security-downgraded:reduced-security"))

        let permissiveBoot = makeHealthyPosture(bootSecurity: .permissiveSecurity)
        XCTAssertFalse(permissiveBoot.tier2Eligible)
        XCTAssertTrue(permissiveBoot.blockingReasons.contains("boot-security-downgraded:permissive-security"))

        // Missing Hardened Runtime or get-task-allow fails closed
        let debugSigned = makeHealthyPosture(hardenedRuntime: false, hasGetTaskAllow: true)
        XCTAssertFalse(debugSigned.tier2Eligible)
        XCTAssertTrue(debugSigned.blockingReasons.contains("hardened-runtime-not-enabled"))
        XCTAssertTrue(debugSigned.blockingReasons.contains("get-task-allow-entitlement-present"))

        // Attached debugger (P_TRACED) fails closed
        let traced = makeHealthyPosture(debuggerAttached: true)
        XCTAssertFalse(traced.tier2Eligible)
        XCTAssertTrue(traced.blockingReasons.contains("debugger-attached-p-traced"))

        // Unenrolled MDM passes Tier 2 Confidential but fails Tier 2 Strict MDM
        let noMDM = makeHealthyPosture(mdmEnrolled: false, mdmADESupervised: false, mdmCertValid: false)
        XCTAssertTrue(noMDM.tier2Eligible)
        XCTAssertFalse(noMDM.tier2StrictMDMEligible)
        XCTAssertEqual(noMDM.highestEligibleTier, .tier2Confidential)
        XCTAssertTrue(noMDM.strictMDMBlockingReasons.contains("mdm-not-enrolled"))
        XCTAssertTrue(noMDM.strictMDMBlockingReasons.contains("mdm-not-ade-supervised"))
        XCTAssertTrue(noMDM.strictMDMBlockingReasons.contains("managed-device-attestation-cert-invalid"))
    }

    func testProfilesEnrollmentParserAndAntiTamperGuardInTests() {
        let enrolled = HostSecurityVerifier.parseProfilesEnrollmentOutput("Enrolled via DEP: Yes\nMDM enrollment: Yes (User Approved)")
        XCTAssertTrue(enrolled.isEnrolled)
        XCTAssertTrue(enrolled.isADESupervised)

        let unenrolled = HostSecurityVerifier.parseProfilesEnrollmentOutput("Enrolled via DEP: No\nMDM enrollment: No")
        XCTAssertFalse(unenrolled.isEnrolled)
        XCTAssertFalse(unenrolled.isADESupervised)

        // AntiTamperGuard safely skips PT_DENY_ATTACH under xctest
        let guardImpl = AntiTamperGuard()
        XCTAssertTrue(AntiTamperGuard.isRunningUnderTests())
        XCTAssertEqual(guardImpl.enableDenyAttach(forceInTests: false), .skippedInTestEnvironment)
    }

    func testManagedDeviceAttestationVerifierValidatesRealX509Chain() throws {
        // Generate an ephemeral self-signed X.509 cert via openssl to verify real Security.framework parsing & trust
        let keyURL = tempDir.appendingPathComponent("test-ca.key")
        let certURL = tempDir.appendingPathComponent("test-ca.pem")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = [
            "req", "-x509", "-newkey", "rsa:2048",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-days", "7",
            "-nodes",
            "-sha256",
            "-subj", "/CN=mac-runner-device-C02TEST1234"
        ]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let pemData = try Data(contentsOf: certURL)

        // Valid chain pinned to itself + matching hardware ID
        let ok = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: pemData,
            pinnedRootsData: pemData,
            expectedHardwareIdentifier: "C02TEST1234"
        )
        XCTAssertTrue(ok.isValid, ok.errorMessage ?? "")
        XCTAssertTrue(ok.hardwareBindingVerified)
        XCTAssertEqual(ok.chainLength, 1)
        XCTAssertNotNil(ok.leafSHA256)

        // Mismatched hardware ID must fail
        let badHW = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: pemData,
            pinnedRootsData: pemData,
            expectedHardwareIdentifier: "WRONG-SERIAL-999"
        )
        XCTAssertFalse(badHW.isValid)
        XCTAssertFalse(badHW.hardwareBindingVerified)

        // Corrupt PEM must fail
        let corrupt = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: Data("not-a-cert".utf8)
        )
        XCTAssertFalse(corrupt.isValid)
    }

    // MARK: - 2. Confidential Session (X25519 + HKDF-SHA256 + ChaCha20-Poly1305) & Host Blindness

    func testConfidentialSessionRoundTripHostBlindnessAndReplayProtection() async throws {
        let leaseID = UUID()
        let guest = ConfidentialGuestSession(leaseID: leaseID)
        let guestHandshake = guest.makeHandshake()

        let tenant = try ConfidentialTenantSession(guestHandshake: guestHandshake)
        try guest.completeHandshake(with: tenant.tenantHandshake)

        let relay = ConfidentialHostRelay(sessionID: guest.sessionID, leaseID: leaseID)

        // Tenant -> Guest secret payload
        let secretPayload = Data("API_KEY=sk-ultra-secret-tenant-token-9999".utf8)
        let envToGuest = try tenant.seal(secretPayload)

        // Host relay only sees opaque ciphertext — plaintext is never present
        XCTAssertFalse(envToGuest.sealedPayloadBase64.contains("sk-ultra-secret"))
        let decodedCiphertext = Data(base64Encoded: envToGuest.sealedPayloadBase64)!
        XCTAssertNil(decodedCiphertext.range(of: Data("sk-ultra-secret".utf8)))

        let relayedToGuest = try await relay.forward(envToGuest)
        let decryptedAtGuest = try guest.open(relayedToGuest)
        XCTAssertEqual(decryptedAtGuest, secretPayload)

        // Guest -> Tenant output payload
        let outputPayload = Data("model-weights-sha256=abcdef123456".utf8)
        let envToTenant = try guest.seal(outputPayload)
        let relayedToTenant = try await relay.forward(envToTenant)
        let decryptedAtTenant = try tenant.open(relayedToTenant)
        XCTAssertEqual(decryptedAtTenant, outputPayload)

        let relayCount = await relay.relayedEnvelopeCount
        XCTAssertEqual(relayCount, 2)

        // Replay must be rejected by both relay and guest
        do {
            _ = try await relay.forward(envToGuest)
            XCTFail("Relay must reject replayed sequence number")
        } catch let error as ConfidentialSessionError {
            if case .replayDetected = error { /* expected */ } else { XCTFail("Unexpected error: \(error)") }
        }

        // Tampering with ciphertext must fail ChaCha20-Poly1305 AEAD verification
        let env2 = try tenant.seal(Data("second-message".utf8))
        var tampered = env2
        var bytes = Data(base64Encoded: tampered.sealedPayloadBase64)!
        bytes[bytes.count - 1] ^= 0xFF
        tampered.sealedPayloadBase64 = bytes.base64EncodedString()
        XCTAssertThrowsError(try guest.open(tampered)) { error in
            XCTAssertEqual(error as? ConfidentialSessionError, .decryptionFailed)
        }

        // Teardown zeroizes keys
        guest.closeAndZeroize()
        XCTAssertThrowsError(try guest.seal(Data("after-close".utf8))) { error in
            XCTAssertEqual(error as? ConfidentialSessionError, .sessionClosed)
        }
    }

    func testConfidentialGuestBootstrapGeneratesHardenedScript() throws {
        let bootstrap = ConfidentialGuestBootstrap(
            leaseID: UUID(),
            scratchVolumeSizeMB: 1024,
            tenantTunnelEndpoint: "wg.tenant.example:51820"
        )
        let json = try bootstrap.jsonPayload()
        XCTAssertTrue(json.contains("AES-256-XTS"))
        XCTAssertTrue(json.contains("wg.tenant.example:51820"))

        let script = bootstrap.renderGuestBootstrapScript()
        XCTAssertTrue(script.contains("vm.compressor_mode=2"))
        XCTAssertTrue(script.contains("hdiutil attach -nomount ram://"))
        XCTAssertTrue(script.contains("diskutil apfs create"))
        XCTAssertTrue(script.contains("trap cleanup_confidential_guest EXIT INT TERM"))
    }

    // MARK: - 3. Secure Wipe & Tier 2 Fail-Closed Lease Admission

    func testAPFSCloneManagerSecureWipeRemovesEphemeralWorkspace() throws {
        let vmRoot = tempDir.appendingPathComponent("vms", isDirectory: true)
        let cloneMgr = APFSCloneManager(rootDirectory: vmRoot)
        let vmID = UUID()
        let snap = try cloneMgr.createEphemeralSnapshot(vmID: vmID, baseImageURL: baseImageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snap.diskImageURL.path))

        try cloneMgr.wipeEphemeralWorkspace(for: vmID, secureWipe: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snap.workspaceDirectory.path))

        // Crash-recovery orphan sweep with secure wipe
        let orphanID = UUID()
        let orphanSnap = try cloneMgr.createEphemeralSnapshot(vmID: orphanID, baseImageURL: baseImageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanSnap.workspaceDirectory.path))
        let removed = try cloneMgr.sweepOrphanedWorkspaces(keeping: [], secureWipe: true)
        XCTAssertEqual(removed.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanSnap.workspaceDirectory.path))
    }

    func testTier2LeaseManagerFailsClosedAndTerminatesOnMidLeaseDebugger() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-lease", isDirectory: true)
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attestService = HardwareAttestationService(storageDirectory: tempDir.appendingPathComponent("attest"), forceSoftwareFallback: true)
        let mockAntiTamper = MockAntiTamperGuard(debuggerAttached: false)

        // 1) Failing host posture must fail closed
        let badPosture = makeHealthyPosture(sipRawConfig: 0x0002, sipEnabled: false)
        let blockedManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attestService,
            securityTier: .tier2Confidential,
            antiTamper: mockAntiTamper,
            postureProvider: { badPosture }
        )

        let testQuota = VMQuota(
            vcpus: MacOSVMConstants.minimumVCPUs,
            memoryBytes: MacOSVMConstants.minimumMemoryBytes,
            diskBytes: MacOSVMConstants.minimumDiskBytes
        )

        let tier2Profile = VMProfile(
            name: "tier2-vm-1",
            baseImagePath: baseImageURL.path,
            quota: testQuota,
            securityPolicy: .tier2Confidential
        )
        let (rejectedLease, rejectedReceipt) = try await blockedManager.requestLease(
            ComputeLeaseRequest(tenantID: "tenant-a", vmProfile: tier2Profile)
        )
        XCTAssertEqual(rejectedLease.status, .rejected)
        XCTAssertTrue(rejectedLease.rejectionReasons.contains(.securityTierNotMet))
        XCTAssertTrue(LeaseReceipt.verify(rejectedReceipt))
        XCTAssertFalse(rejectedReceipt.payload.devOverride)

        // 2) Tier 1 VM policy submitted to a Tier 2 LeaseManager must be rejected
        let goodPosture = makeHealthyPosture()
        let tier2Manager = LeaseManager(
            vmManager: vmManager,
            attestationService: attestService,
            securityTier: .tier2Confidential,
            requireEgressTunnelForTier2: true,
            antiTamper: mockAntiTamper,
            postureProvider: { goodPosture }
        )
        let tier1Profile = VMProfile(
            name: "tier1-vm-bad",
            baseImagePath: baseImageURL.path,
            quota: testQuota,
            securityPolicy: VMSecurityPolicy(
                allowHostFolderMounts: false,
                allowClipboardSharing: false,
                wipeEphemeralDiskOnTeardown: true,
                networkPolicy: .airGapped
            )
        )
        let (badPolicyLease, _) = try await tier2Manager.requestLease(
            ComputeLeaseRequest(tenantID: "tenant-a", vmProfile: tier1Profile)
        )
        XCTAssertEqual(badPolicyLease.status, .rejected)
        XCTAssertTrue(badPolicyLease.rejectionReasons.contains(.egressTunnelRequired))

        // 3) Valid Tier 2 + egress tunnel profile is admitted
        let tunnel = EgressTunnelConfig(provider: .wireguard, interfaceName: "utun4", endpoint: "relay.example:51820")
        let fullTier2Profile = VMProfile(
            name: "tier2-vm-ok",
            baseImagePath: baseImageURL.path,
            quota: testQuota,
            securityPolicy: .tier2Confidential(egressTunnel: tunnel)
        )
        let (admittedLease, admittedReceipt) = try await tier2Manager.requestLease(
            ComputeLeaseRequest(tenantID: "tenant-b", vmProfile: fullTier2Profile)
        )
        XCTAssertEqual(admittedLease.status, .active)
        XCTAssertTrue(LeaseReceipt.verify(admittedReceipt))
        XCTAssertEqual(admittedReceipt.payload.securityTier, .tier2Confidential)
        XCTAssertFalse(admittedReceipt.payload.devOverride)

        // 4) Mid-lease debugger attachment (P_TRACED) immediately terminates VM and wipes workspace
        mockAntiTamper.setDebuggerAttached(true)
        let killReceipts = try await tier2Manager.verifyActiveLeasesIntegrity()
        XCTAssertEqual(killReceipts.count, 1)
        if let firstKill = killReceipts.first {
            XCTAssertEqual(firstKill.payload.status, .terminated)
            XCTAssertEqual(firstKill.payload.terminationReason, LeaseRejectionReason.antiTamperDebuggerDetected.rawValue)
            XCTAssertTrue(LeaseReceipt.verify(firstKill))
        }
        let remainingActive = await tier2Manager.activeLeases()
        XCTAssertTrue(remainingActive.isEmpty)

        // 5) allowUnverifiedLocalDev stamps devOverride == true on receipts
        let devManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attestService,
            securityTier: .tier2Confidential,
            allowUnverifiedLocalDev: true,
            antiTamper: MockAntiTamperGuard(debuggerAttached: false),
            postureProvider: { badPosture }
        )
        let (devLease, devReceipt) = try await devManager.requestLease(
            ComputeLeaseRequest(tenantID: "local-dev", vmProfile: tier2Profile)
        )
        XCTAssertEqual(devLease.status, .active)
        XCTAssertTrue(devReceipt.payload.devOverride)
        XCTAssertTrue(LeaseReceipt.verify(devReceipt))
    }

    // MARK: - 4. Tier2AttestationVerifier Accept / Reject Matrix

    func testTier2AttestationVerifierAcceptAndRejectCases() throws {
        let healthy = makeHealthyPosture()
        let report = try makeSignedReport(posture: healthy, challenge: "nonce-42")

        let policy = Tier2VerificationPolicy(
            requiredTier: .tier2Confidential,
            maxReportAgeSeconds: 300,
            requireSecureEnclaveKey: true,
            requireVerifiedFullBootSecurity: true,
            expectedTeamID: "TEAM123456",
            allowedBinarySHA256s: [healthy.codeSignature.binarySHA256!],
            rejectDevOverrides: true
        )

        // Accept valid Tier 2 report
        let ok = Tier2AttestationVerifier.verify(report, policy: policy, expectedChallenge: "nonce-42")
        XCTAssertTrue(ok.isValid, "Expected valid report, got: \(ok.failureReasons)")
        XCTAssertEqual(ok.verifiedTier, .tier2Confidential)

        // Accept valid Tier 2 Strict MDM report
        let strictOK = Tier2AttestationVerifier.verify(
            report,
            policy: .tier2StrictMDM(expectedTeamID: "TEAM123456", allowedBinarySHA256s: [healthy.codeSignature.binarySHA256!]),
            expectedChallenge: "nonce-42"
        )
        XCTAssertTrue(strictOK.isValid, "Expected valid strict MDM report, got: \(strictOK.failureReasons)")
        XCTAssertEqual(strictOK.verifiedTier, .tier2StrictMDM)

        // Reject wrong challenge
        let badChallenge = Tier2AttestationVerifier.verify(report, policy: policy, expectedChallenge: "wrong-nonce")
        XCTAssertFalse(badChallenge.isValid)
        XCTAssertTrue(badChallenge.failureReasons.contains("challenge-nonce-mismatch"))

        // Reject expired timestamp
        let expiredReport = try makeSignedReport(
            posture: healthy,
            challenge: "nonce-42",
            timestamp: Date().addingTimeInterval(-600)
        )
        let expired = Tier2AttestationVerifier.verify(expiredReport, policy: policy, expectedChallenge: "nonce-42")
        XCTAssertFalse(expired.isValid)
        XCTAssertTrue(expired.failureReasons.contains("attestation-expired"))

        // Reject devOverride == true unconditionally
        let devReport = try makeSignedReport(posture: healthy, challenge: "nonce-42", devOverride: true)
        let devRejected = Tier2AttestationVerifier.verify(devReport, policy: policy, expectedChallenge: "nonce-42")
        XCTAssertFalse(devRejected.isValid)
        XCTAssertTrue(devRejected.failureReasons.contains("dev-override-rejected"))

        // Reject software fallback key
        let swReport = try makeSignedReport(
            posture: makeHealthyPosture(seKeyBacked: false),
            challenge: "nonce-42",
            keyBackingOverride: .softwareFallback
        )
        let swRejected = Tier2AttestationVerifier.verify(swReport, policy: policy, expectedChallenge: "nonce-42")
        XCTAssertFalse(swRejected.isValid)
        XCTAssertTrue(swRejected.failureReasons.contains("key-not-secure-enclave-backed"))

        // Reject non-allowlisted binary SHA-256
        let wrongHashPolicy = Tier2VerificationPolicy(
            requiredTier: .tier2Confidential,
            expectedTeamID: "TEAM123456",
            allowedBinarySHA256s: ["0000000000000000000000000000000000000000000000000000000000000000"]
        )
        let hashRejected = Tier2AttestationVerifier.verify(report, policy: wrongHashPolicy, expectedChallenge: "nonce-42")
        XCTAssertFalse(hashRejected.isValid)
        XCTAssertTrue(hashRejected.failureReasons.contains("binary-sha256-not-allowlisted"))
    }

    // MARK: - 5. Hardened pf Rules (CGNAT + Multicast + RFC1918) & Config / CLI

    func testPacketFilterRulesBlockCGNATMulticastAndRFC1918() throws {
        let rules = try PacketFilterRuleGenerator.generateRules(for: .isolatedDefault)
        XCTAssertTrue(rules.contains("100.64.0.0/10"), "pf rules must block RFC6598 CGNAT")
        XCTAssertTrue(rules.contains("224.0.0.0/4"), "pf rules must block IPv4 multicast")
        XCTAssertTrue(rules.contains("ff00::/8"), "pf rules must block IPv6 multicast")
        XCTAssertTrue(rules.contains("10.0.0.0/8"))
        XCTAssertTrue(rules.contains("172.16.0.0/12"))
        XCTAssertTrue(rules.contains("192.168.0.0/16"))
        XCTAssertTrue(rules.contains("169.254.0.0/16"))
        XCTAssertTrue(rules.contains("port 5353"))

        // Disabling CGNAT or multicast blocking must fail validation
        var badCGNAT = VMNetworkPolicy.isolatedDefault
        badCGNAT.blockCGNAT = false
        XCTAssertThrowsError(try badCGNAT.validate())

        var badMulticast = VMNetworkPolicy.isolatedDefault
        badMulticast.blockMulticast = false
        XCTAssertThrowsError(try badMulticast.validate())
    }

    func testDeclarativeConfigAndSecurityCheckCLIParsing() throws {
        let yaml = """
        version: 1
        security_tier: tier2-mdm
        expected_team_id: ABCD123456
        compute:
          operating-mode: dedicated
          max-vm-slots: 2
          network-mode: egress-tunnel
          egress_tunnel:
            provider: wireguard
            interface: utun4
            endpoint: relay.example.net:51820
        runners: []
        """
        let config = try DeclarativeConfig.parse(yaml)
        XCTAssertEqual(config.resolvedSecurityTier(), .tier2StrictMDM)
        XCTAssertEqual(config.resolvedExpectedTeamID(), "ABCD123456")

        let secCmd = try SecurityCheckCommand.parse([
            "--tier", "2-mdm",
            "--expected-team-id", "ABCD123456",
            "--json"
        ]).get()
        XCTAssertEqual(secCmd.targetTier, .tier2StrictMDM)
        XCTAssertEqual(secCmd.expectedTeamID, "ABCD123456")
        XCTAssertTrue(secCmd.json)

        let attestCmd = try AttestCommand.parse([
            "--challenge", "abc",
            "--tier", "2",
            "--expected-team-id", "ABCD123456",
            "--json"
        ]).get()
        XCTAssertEqual(attestCmd.targetTier, .tier2Confidential)
        XCTAssertEqual(attestCmd.expectedTeamID, "ABCD123456")
    }
}
