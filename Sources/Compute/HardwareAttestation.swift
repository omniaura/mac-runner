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

    static let currentSchemaVersion = 1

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
        try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)

        let lockFilePath = storageDirectory.appendingPathComponent("identity-key.lock").path
        let lockFD = open(lockFilePath, O_CREAT | O_RDWR, 0o600)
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
                data = try Data(contentsOf: keyFileURL)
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
        try encoded.write(to: keyFileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)

        cachedKey = created
        return created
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
    /// and an optional verifier-supplied challenge nonce.
    func attest(
        capabilities: HostCapabilities,
        benchmark: BenchmarkResult? = nil,
        challengeNonce: String? = nil,
        timestamp: Date = Date()
    ) throws -> AttestationReport {
        let pub = try publicKey()
        let backing = try keyBacking
        let node = try nodeID()
        let capDigest = try capabilities.canonicalDigest()
        let benchDigest = try benchmark?.canonicalDigest()

        let payload = AttestationPayload(
            schemaVersion: AttestationPayload.currentSchemaVersion,
            nodeId: node,
            timestamp: timestamp,
            challengeNonce: challengeNonce,
            hardwareFingerprint: capabilities.hardwareFingerprint,
            capabilitiesDigest: capDigest,
            benchmarkDigest: benchDigest,
            keyBacking: backing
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
        if let expectedChallenge, report.payload.challengeNonce != expectedChallenge {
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
        // Verify nodeId matches the public key fingerprint
        guard let pubData = Data(base64Encoded: report.publicKeyBase64) else {
            return false
        }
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
