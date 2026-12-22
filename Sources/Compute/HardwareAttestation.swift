import CryptoKit
import Darwin
import Foundation

/// Where the node's P-256 attestation private key is stored.
enum AttestationKeyBacking: String, Codable, Sendable, Equatable {
    case secureEnclave = "secure-enclave"
    case softwareFallback = "software-fallback"
}

/// Canonical payload signed by the node's attestation key.
struct AttestationPayload: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var nodeId: String
    var timestamp: Date
    var challengeNonce: String?
    var hardwareFingerprint: String
    var capabilitiesDigest: String
    var benchmarkDigest: String?
    var keyBacking: AttestationKeyBacking
    /// Security tier advertised by this node (signed inside the payload).
    var securityTier: SecurityTier
    /// Whether this host satisfies all Tier 2 Confidential gates without dev overrides.
    var tier2Eligible: Bool
    /// SHA-256 hex digest of the running `mac-runner` binary.
    var runnerBinarySHA256: String?
    /// Explicit machine-readable reasons blocking Tier 2 eligibility (empty when eligible).
    var blockingReasons: [String]
    /// Full signed host security posture snapshot (SIP, SSV, Boot Security, Hardened Runtime, MDM).
    var hostSecurityPosture: HostSecurityPosture?
    /// Stamped `true` ONLY when `allowUnverifiedLocalDev` is enabled; always rejected by `Tier2AttestationVerifier`.
    var devOverride: Bool

    static let currentSchemaVersion = 2

    init(
        schemaVersion: Int = AttestationPayload.currentSchemaVersion,
        nodeId: String,
        timestamp: Date,
        challengeNonce: String? = nil,
        hardwareFingerprint: String,
        capabilitiesDigest: String,
        benchmarkDigest: String? = nil,
        keyBacking: AttestationKeyBacking,
        securityTier: SecurityTier = .tier1Standard,
        tier2Eligible: Bool = false,
        runnerBinarySHA256: String? = nil,
        blockingReasons: [String] = [],
        hostSecurityPosture: HostSecurityPosture? = nil,
        devOverride: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.nodeId = nodeId
        self.timestamp = timestamp
        self.challengeNonce = challengeNonce
        self.hardwareFingerprint = hardwareFingerprint
        self.capabilitiesDigest = capabilitiesDigest
        self.benchmarkDigest = benchmarkDigest
        self.keyBacking = keyBacking
        self.securityTier = securityTier
        self.tier2Eligible = tier2Eligible
        self.runnerBinarySHA256 = runnerBinarySHA256
        self.blockingReasons = blockingReasons
        self.hostSecurityPosture = hostSecurityPosture
        self.devOverride = devOverride
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        nodeId = try c.decode(String.self, forKey: .nodeId)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        challengeNonce = try c.decodeIfPresent(String.self, forKey: .challengeNonce)
        hardwareFingerprint = try c.decode(String.self, forKey: .hardwareFingerprint)
        capabilitiesDigest = try c.decode(String.self, forKey: .capabilitiesDigest)
        benchmarkDigest = try c.decodeIfPresent(String.self, forKey: .benchmarkDigest)
        keyBacking = try c.decode(AttestationKeyBacking.self, forKey: .keyBacking)
        securityTier = try c.decodeIfPresent(SecurityTier.self, forKey: .securityTier) ?? .tier1Standard
        tier2Eligible = try c.decodeIfPresent(Bool.self, forKey: .tier2Eligible) ?? false
        runnerBinarySHA256 = try c.decodeIfPresent(String.self, forKey: .runnerBinarySHA256)
        blockingReasons = try c.decodeIfPresent([String].self, forKey: .blockingReasons) ?? []
        hostSecurityPosture = try c.decodeIfPresent(HostSecurityPosture.self, forKey: .hostSecurityPosture)
        devOverride = try c.decodeIfPresent(Bool.self, forKey: .devOverride) ?? false
    }

    func canonicalJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// Signed hardware attestation report returned by `mac-runner attest`.
struct AttestationReport: Codable, Sendable, Equatable {
    var payload: AttestationPayload
    var publicKeyPEM: String
    var publicKeyBase64: String
    var signatureAlgorithm: String
    var signatureBase64: String

    static let defaultSignatureAlgorithm = "ECDSA-P256-SHA256"
}

enum HardwareAttestationError: LocalizedError, Equatable {
    case keyGenerationFailed(String)
    case signingFailed(String)
    case invalidPublicKey

    var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let reason):
            return "Failed to initialize attestation signing key: \(reason)"
        case .signingFailed(let reason):
            return "Failed to sign attestation payload: \(reason)"
        case .invalidPublicKey:
            return "Invalid P-256 attestation public key"
        }
    }
}

/// Manages a persistent P-256 node identity key backed by Apple's Secure Enclave
/// (`CryptoKit.SecureEnclave.P256.Signing.PrivateKey`) with a clean software fallback
/// for unsigned binaries and CI test environments.
final class HardwareAttestationService: @unchecked Sendable {
    private enum KeyKind {
        case secureEnclave(SecureEnclave.P256.Signing.PrivateKey)
        case software(P256.Signing.PrivateKey)
    }

    private struct StoredKeyEnvelope: Codable {
        var backing: AttestationKeyBacking
        var dataRepresentationBase64: String
    }

    let storageDirectory: URL
    let keyFileURL: URL
    let forceSoftwareFallback: Bool

    private let lock = NSLock()
    private var cachedKey: KeyKind?

    init(
        storageDirectory: URL = HardwareAttestationService.defaultStorageDirectory(),
        forceSoftwareFallback: Bool = false
    ) {
        self.storageDirectory = storageDirectory
        self.keyFileURL = storageDirectory.appendingPathComponent("identity-key.json")
        self.forceSoftwareFallback = forceSoftwareFallback
    }

    static func defaultStorageDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home
            .appendingPathComponent(".mac-runner", isDirectory: true)
            .appendingPathComponent("attestation", isDirectory: true)
    }

    // MARK: - Key Management

    /// Loads the persisted key or generates a new one (preferring Apple Secure Enclave),
    /// serialized across processes with an advisory `flock` lock file.
    private func loadOrCreateKey() throws -> KeyKind {
        lock.lock()
        defer { lock.unlock() }

        if let cachedKey {
            return cachedKey
        }

        let fm = FileManager.default
        try fm.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storageDirectory.path)

        let lockFilePath = storageDirectory.appendingPathComponent("identity-key.lock").path
        let lockFD = open(lockFilePath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw HardwareAttestationError.keyGenerationFailed("Could not open lock file at '\(lockFilePath)'")
        }
        defer {
            flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        if flock(lockFD, LOCK_EX) != 0 {
            throw HardwareAttestationError.keyGenerationFailed("Could not acquire lock on '\(lockFilePath)'")
        }

        // Re-check disk after acquiring the cross-process lock so concurrent first-run
        // processes converge on the same persisted identity key. If an identity file
        // already exists, never overwrite it on read/decode/restore failure.
        if fm.fileExists(atPath: keyFileURL.path) {
            let data: Data
            do {
                data = try HostSecurityVerifier.readRegularFileSafely(
                    atPath: keyFileURL.path,
                    maxBytes: 64 * 1024
                )
            } catch {
                throw HardwareAttestationError.keyGenerationFailed(
                    "Failed to read existing attestation identity at '\(keyFileURL.path)': \(error.localizedDescription)"
                )
            }
            let envelope: StoredKeyEnvelope
            do {
                envelope = try JSONDecoder().decode(StoredKeyEnvelope.self, from: data)
            } catch {
                throw HardwareAttestationError.keyGenerationFailed(
                    "Failed to decode existing attestation identity at '\(keyFileURL.path)': \(error.localizedDescription)"
                )
            }
            guard let raw = Data(base64Encoded: envelope.dataRepresentationBase64) else {
                throw HardwareAttestationError.keyGenerationFailed(
                    "Corrupted base64 key representation in '\(keyFileURL.path)'"
                )
            }
            switch envelope.backing {
            case .secureEnclave:
                guard !forceSoftwareFallback, SecureEnclave.isAvailable else {
                    throw HardwareAttestationError.keyGenerationFailed(
                        "Existing identity at '\(keyFileURL.path)' requires Apple Secure Enclave, which is unavailable in this environment"
                    )
                }
                do {
                    let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: raw)
                    let loaded = KeyKind.secureEnclave(key)
                    cachedKey = loaded
                    return loaded
                } catch {
                    throw HardwareAttestationError.keyGenerationFailed(
                        "Failed to restore Secure Enclave key from '\(keyFileURL.path)': \(error.localizedDescription)"
                    )
                }
            case .softwareFallback:
                do {
                    let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
                    let loaded = KeyKind.software(key)
                    cachedKey = loaded
                    return loaded
                } catch {
                    throw HardwareAttestationError.keyGenerationFailed(
                        "Failed to restore software key from '\(keyFileURL.path)': \(error.localizedDescription)"
                    )
                }
            }
        }

        let created: KeyKind
        let envelope: StoredKeyEnvelope

        if !forceSoftwareFallback && SecureEnclave.isAvailable {
            do {
                let seKey = try SecureEnclave.P256.Signing.PrivateKey()
                created = .secureEnclave(seKey)
                envelope = StoredKeyEnvelope(
                    backing: .secureEnclave,
                    dataRepresentationBase64: seKey.dataRepresentation.base64EncodedString()
                )
            } catch {
                // Unsigned CLI binaries or sandboxed CI runners may not have Keychain/SE access.
                let swKey = P256.Signing.PrivateKey()
                created = .software(swKey)
                envelope = StoredKeyEnvelope(
                    backing: .softwareFallback,
                    dataRepresentationBase64: swKey.rawRepresentation.base64EncodedString()
                )
            }
        } else {
            let swKey = P256.Signing.PrivateKey()
            created = .software(swKey)
            envelope = StoredKeyEnvelope(
                backing: .softwareFallback,
                dataRepresentationBase64: swKey.rawRepresentation.base64EncodedString()
            )
        }

        let encoded = try JSONEncoder().encode(envelope)
        try Self.writePrivateFileAtomically(encoded, to: keyFileURL)

        cachedKey = created
        return created
    }

    /// Writes sensitive key material directly with `0o600` mode using `O_CREAT | O_EXCL | O_NOFOLLOW`,
    /// `fsync`, and atomic `rename` so the key file is never briefly world-readable.
    private static func writePrivateFileAtomically(_ data: Data, to destination: URL) throws {
        let tmpURL = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".identity-key.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw HardwareAttestationError.keyGenerationFailed("Failed to create temp key file (errno \(errno))")
        }
        var closed = false
        defer {
            if !closed { Darwin.close(fd) }
        }

        let writeOK: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
        guard writeOK else {
            Darwin.close(fd)
            closed = true
            _ = Darwin.unlink(tmpURL.path)
            throw HardwareAttestationError.keyGenerationFailed("Failed writing attestation key file")
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        closed = true

        guard Darwin.rename(tmpURL.path, destination.path) == 0 else {
            let code = errno
            _ = Darwin.unlink(tmpURL.path)
            throw HardwareAttestationError.keyGenerationFailed("Failed to commit attestation key file (errno \(code))")
        }
    }

    var keyBacking: AttestationKeyBacking {
        get throws {
            switch try loadOrCreateKey() {
            case .secureEnclave: return .secureEnclave
            case .software: return .softwareFallback
            }
        }
    }

    func publicKey() throws -> P256.Signing.PublicKey {
        switch try loadOrCreateKey() {
        case .secureEnclave(let key): return key.publicKey
        case .software(let key): return key.publicKey
        }
    }

    func publicKeyBase64() throws -> String {
        try publicKey().x963Representation.base64EncodedString()
    }

    func publicKeyPEM() throws -> String {
        try publicKey().pemRepresentation
    }

    /// Stable node identifier derived from the SHA-256 fingerprint of the public key.
    func nodeID() throws -> String {
        let pub = try publicKey().x963Representation
        let hex = SHA256.hash(data: pub).prefix(16).map { String(format: "%02x", $0) }.joined()
        return "node-\(hex)"
    }

    /// Signs arbitrary bytes using ECDSA P-256 over SHA-256, returning base64 DER signature.
    func sign(data: Data) throws -> String {
        do {
            switch try loadOrCreateKey() {
            case .secureEnclave(let key):
                let sig = try key.signature(for: data)
                return sig.derRepresentation.base64EncodedString()
            case .software(let key):
                let sig = try key.signature(for: data)
                return sig.derRepresentation.base64EncodedString()
            }
        } catch {
            throw HardwareAttestationError.signingFailed(error.localizedDescription)
        }
    }

    /// Produces a signed `AttestationReport` binding host capabilities, optional benchmark,
    /// full `HostSecurityPosture`, binary SHA-256, Tier 2 eligibility, and verifier challenge nonce.
    func attest(
        capabilities: HostCapabilities,
        benchmark: BenchmarkResult? = nil,
        challengeNonce: String? = nil,
        hostSecurityPosture: HostSecurityPosture? = nil,
        securityTier: SecurityTier? = nil,
        devOverride: Bool = false,
        timestamp: Date = Date()
    ) throws -> AttestationReport {
        let pub = try publicKey()
        let backing = try keyBacking
        let node = try nodeID()
        let capDigest = try capabilities.canonicalDigest()
        let benchDigest = try benchmark?.canonicalDigest()

        let effectiveTier = securityTier ?? hostSecurityPosture?.highestEligibleTier ?? .tier1Standard
        let tier2Eligible = hostSecurityPosture?.tier2Eligible ?? false
        let binarySHA256 = hostSecurityPosture?.codeSignature.binarySHA256
        let blockingReasons: [String]
        if let posture = hostSecurityPosture {
            blockingReasons = effectiveTier == .tier2StrictMDM
                ? posture.strictMDMBlockingReasons
                : posture.blockingReasons
        } else {
            blockingReasons = []
        }

        let payload = AttestationPayload(
            schemaVersion: AttestationPayload.currentSchemaVersion,
            nodeId: node,
            timestamp: timestamp,
            challengeNonce: challengeNonce,
            hardwareFingerprint: capabilities.hardwareFingerprint,
            capabilitiesDigest: capDigest,
            benchmarkDigest: benchDigest,
            keyBacking: backing,
            securityTier: effectiveTier,
            tier2Eligible: tier2Eligible,
            runnerBinarySHA256: binarySHA256,
            blockingReasons: blockingReasons,
            hostSecurityPosture: hostSecurityPosture,
            devOverride: devOverride
        )

        let payloadData = try payload.canonicalJSONData()
        let signatureBase64 = try sign(data: payloadData)

        return AttestationReport(
            payload: payload,
            publicKeyPEM: pub.pemRepresentation,
            publicKeyBase64: pub.x963Representation.base64EncodedString(),
            signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
            signatureBase64: signatureBase64
        )
    }

    // MARK: - Verification

    /// Cryptographically verifies an `AttestationReport` (and optional expected challenge nonce).
    static func verify(_ report: AttestationReport, expectedChallenge: String? = nil) -> Bool {
        if let expectedChallenge {
            guard !expectedChallenge.isEmpty, report.payload.challengeNonce == expectedChallenge else {
                return false
            }
        }
        guard report.payload.schemaVersion >= 1,
              report.payload.schemaVersion <= AttestationPayload.currentSchemaVersion else {
            return false
        }
        guard report.signatureAlgorithm == AttestationReport.defaultSignatureAlgorithm,
              let payloadData = try? report.payload.canonicalJSONData() else {
            return false
        }
        guard verifySignature(
            data: payloadData,
            signatureBase64: report.signatureBase64,
            publicKeyBase64: report.publicKeyBase64
        ) else {
            return false
        }
        // Verify publicKeyPEM matches publicKeyBase64 (prevents PEM/x963 key confusion).
        guard let pubData = Data(base64Encoded: report.publicKeyBase64),
              let pemKey = try? P256.Signing.PublicKey(pemRepresentation: report.publicKeyPEM),
              pemKey.x963Representation == pubData else {
            return false
        }
        // Verify nodeId matches the public key fingerprint.
        let expectedHex = SHA256.hash(data: pubData).prefix(16).map { String(format: "%02x", $0) }.joined()
        return report.payload.nodeId == "node-\(expectedHex)"
    }

    /// Verifies a base64 DER ECDSA-P256-SHA256 signature against a base64 x963 P-256 public key.
    static func verifySignature(
        data: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) -> Bool {
        guard let pubData = Data(base64Encoded: publicKeyBase64),
              let sigData = Data(base64Encoded: signatureBase64),
              let publicKey = try? P256.Signing.PublicKey(x963Representation: pubData),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: sigData) else {
            return false
        }
        return publicKey.isValidSignature(signature, for: data)
    }
}

// MARK: - Verifier SDK for Renters & Validators (e.g. ditto-subnet)

/// Policy applied by renters and external validators when verifying a node's `AttestationReport`.
struct Tier2VerificationPolicy: Codable, Sendable, Equatable {
    var requiredTier: SecurityTier
    var maxReportAgeSeconds: TimeInterval
    var allowedFutureSkewSeconds: TimeInterval
    var requireSecureEnclaveKey: Bool
    /// When `true`, rejects `.unreadable` boot security in addition to Reduced/Permissive.
    var requireVerifiedFullBootSecurity: Bool
    /// Optional pinned Apple Developer ID Team ID.
    var expectedTeamID: String?
    /// Optional allowlist of approved release `mac-runner` binary SHA-256 hex digests.
    var allowedBinarySHA256s: Set<String>?
    /// Always reject `devOverride == true` reports in production verification.
    var rejectDevOverrides: Bool
    /// When `true` (e.g. Ditto `public_pool` admission), requires all self-hostable isolation gates:
    /// `userspaceNetworkIsolated`, `egressRelayEnforced`, `egressPolicy == .dittoRelay`,
    /// `unprivilegedWorkerUser`, and `seatbeltSandboxActive`.
    var requireSelfHostableIsolation: Bool

    static let tier2Confidential = Tier2VerificationPolicy(
        requiredTier: .tier2Confidential,
        maxReportAgeSeconds: 300,
        allowedFutureSkewSeconds: 30,
        requireSecureEnclaveKey: true,
        requireVerifiedFullBootSecurity: false,
        expectedTeamID: nil,
        allowedBinarySHA256s: nil,
        rejectDevOverrides: true,
        requireSelfHostableIsolation: false
    )

    /// Self-hostable `public_pool` admission policy: Tier 2 Confidential + userspace network bridge +
    /// mandatory Ditto Egress Relay (`ditto_relay`) + unprivileged worker user + active Seatbelt sandbox.
    static let publicPoolTier2 = Tier2VerificationPolicy(
        requiredTier: .tier2Confidential,
        maxReportAgeSeconds: 300,
        allowedFutureSkewSeconds: 30,
        requireSecureEnclaveKey: true,
        requireVerifiedFullBootSecurity: false,
        expectedTeamID: nil,
        allowedBinarySHA256s: nil,
        rejectDevOverrides: true,
        requireSelfHostableIsolation: true
    )

    static func tier2StrictMDM(
        expectedTeamID: String,
        allowedBinarySHA256s: Set<String>? = nil,
        requireSelfHostableIsolation: Bool = false
    ) -> Tier2VerificationPolicy {
        Tier2VerificationPolicy(
            requiredTier: .tier2StrictMDM,
            maxReportAgeSeconds: 300,
            allowedFutureSkewSeconds: 30,
            requireSecureEnclaveKey: true,
            requireVerifiedFullBootSecurity: true,
            expectedTeamID: expectedTeamID,
            allowedBinarySHA256s: allowedBinarySHA256s,
            rejectDevOverrides: true,
            requireSelfHostableIsolation: requireSelfHostableIsolation
        )
    }

    init(
        requiredTier: SecurityTier = .tier2Confidential,
        maxReportAgeSeconds: TimeInterval = 300,
        allowedFutureSkewSeconds: TimeInterval = 30,
        requireSecureEnclaveKey: Bool = true,
        requireVerifiedFullBootSecurity: Bool = false,
        expectedTeamID: String? = nil,
        allowedBinarySHA256s: Set<String>? = nil,
        rejectDevOverrides: Bool = true,
        requireSelfHostableIsolation: Bool = false
    ) {
        self.requiredTier = requiredTier
        self.maxReportAgeSeconds = max(1, maxReportAgeSeconds)
        self.allowedFutureSkewSeconds = max(0, allowedFutureSkewSeconds)
        self.requireSecureEnclaveKey = requireSecureEnclaveKey
        self.requireVerifiedFullBootSecurity = requireVerifiedFullBootSecurity
        self.expectedTeamID = expectedTeamID
        self.allowedBinarySHA256s = allowedBinarySHA256s
        self.rejectDevOverrides = rejectDevOverrides
        self.requireSelfHostableIsolation = requireSelfHostableIsolation
    }
}

/// Structured verdict returned by `Tier2AttestationVerifier.verify(...)`.
struct Tier2VerificationResult: Codable, Sendable, Equatable {
    var isValid: Bool
    var verifiedTier: SecurityTier?
    var nodeId: String
    var binarySHA256: String?
    var failureReasons: [String]
}

/// Cryptographic verifier SDK used by renters and `ditto-subnet` validators before dispatching
/// confidential leases to a Mac compute node.
enum Tier2AttestationVerifier {
    /// Verifies a node's `AttestationReport` against `policy` and `expectedChallenge`.
    /// Re-evaluates every host posture gate independently — never blindly trusts self-reported booleans.
    static func verify(
        _ report: AttestationReport,
        policy: Tier2VerificationPolicy = .tier2Confidential,
        expectedChallenge: String,
        now: Date = Date()
    ) -> Tier2VerificationResult {
        var failures: [String] = []
        let payload = report.payload

        // 1. Cryptographic signature, schema version, nodeId fingerprint, and challenge nonce binding
        if expectedChallenge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            failures.append("empty-expected-challenge")
        }
        if payload.challengeNonce != expectedChallenge {
            failures.append("challenge-nonce-mismatch")
        }
        if policy.requiredTier >= .tier2Confidential && payload.schemaVersion < AttestationPayload.currentSchemaVersion {
            failures.append("attestation-schema-version-downgraded")
        }
        if !HardwareAttestationService.verify(report, expectedChallenge: expectedChallenge) {
            failures.append("invalid-attestation-signature")
        }

        // 2. Timestamp freshness (anti-replay)
        let age = now.timeIntervalSince(payload.timestamp)
        if age > policy.maxReportAgeSeconds {
            failures.append("attestation-expired")
        } else if age < -policy.allowedFutureSkewSeconds {
            failures.append("attestation-timestamp-in-future")
        }

        // 3. Reject local dev overrides unconditionally when configured
        if policy.rejectDevOverrides && payload.devOverride {
            failures.append("dev-override-rejected")
        }

        // 4. Secure Enclave key backing
        if policy.requireSecureEnclaveKey && payload.keyBacking != .secureEnclave {
            failures.append("key-not-secure-enclave-backed")
        }

        // 5. Host security posture & independent gate re-evaluation
        if policy.requiredTier >= .tier2Confidential {
            guard let posture = payload.hostSecurityPosture else {
                failures.append("missing-host-security-posture")
                return Tier2VerificationResult(
                    isValid: false,
                    verifiedTier: nil,
                    nodeId: payload.nodeId,
                    binarySHA256: payload.runnerBinarySHA256,
                    failureReasons: failures
                )
            }

            // Cross-check Secure Enclave claim between top-level payload and embedded posture
            if policy.requireSecureEnclaveKey && !posture.secureEnclaveKeyBacked {
                failures.append("posture-secure-enclave-flag-false")
            }

            // Re-run fail-closed gate evaluator directly on the signed posture fields
            let postureBlocks = posture.blockingReasons(
                for: policy.requiredTier,
                expectedTeamID: policy.expectedTeamID
            )
            failures.append(contentsOf: postureBlocks)

            if policy.requireSelfHostableIsolation {
                let isolationBlocks = HostSecurityPosture.computePublicPoolBlockingReasons(
                    userspaceNetworkIsolated: posture.userspaceNetworkIsolated,
                    egressRelayEnforced: posture.egressRelayEnforced,
                    egressPolicy: posture.egressPolicy,
                    unprivilegedWorkerUser: posture.unprivilegedWorkerUser,
                    seatbeltSandboxActive: posture.seatbeltSandboxActive
                )
                failures.append(contentsOf: isolationBlocks)
            }

            if policy.requireVerifiedFullBootSecurity && posture.bootSecurity != .fullSecurity {
                failures.append("boot-security-not-verified-full:\(posture.bootSecurity.rawValue)")
            }

            // Cross-check binary SHA-256 consistency
            if let topHash = payload.runnerBinarySHA256,
               let postureHash = posture.codeSignature.binarySHA256,
               topHash != postureHash {
                failures.append("binary-sha256-inconsistent")
            }

            let effectiveHash = payload.runnerBinarySHA256 ?? posture.codeSignature.binarySHA256
            if let allowlist = policy.allowedBinarySHA256s {
                if let hash = effectiveHash {
                    if !allowlist.contains(hash) {
                        failures.append("binary-sha256-not-allowlisted")
                    }
                } else {
                    failures.append("binary-sha256-missing")
                }
            }
        }

        let uniqueFailures = Array(NSOrderedSet(array: failures)) as? [String] ?? failures
        let valid = uniqueFailures.isEmpty
        return Tier2VerificationResult(
            isValid: valid,
            verifiedTier: valid ? policy.requiredTier : nil,
            nodeId: payload.nodeId,
            binarySHA256: payload.runnerBinarySHA256 ?? payload.hostSecurityPosture?.codeSignature.binarySHA256,
            failureReasons: uniqueFailures
        )
    }
}
