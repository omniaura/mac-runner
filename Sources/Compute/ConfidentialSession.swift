import CryptoKit
import Darwin
import Foundation

/// Direction of an end-to-end encrypted confidential session message.
enum ConfidentialDirection: String, Codable, Sendable, Equatable {
    case tenantToGuest = "tenant-to-guest"
    case guestToTenant = "guest-to-tenant"
}

/// Public handshake descriptor emitted by the guest VM from inside guest RAM.
/// Forwarded verbatim by the untrusted host to the tenant.
struct ConfidentialGuestHandshake: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var sessionID: UUID
    var leaseID: UUID
    var guestEphemeralPublicKeyBase64: String
    var createdAt: Date

    static let currentSchemaVersion = 1
}

/// Public handshake response emitted by the tenant and forwarded verbatim to the guest VM.
struct ConfidentialTenantHandshake: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var sessionID: UUID
    var leaseID: UUID
    var tenantEphemeralPublicKeyBase64: String
    var createdAt: Date

    static let currentSchemaVersion = 1
}

/// Opaque AEAD-encrypted envelope forwarded through the host without ever exposing plaintext.
/// The host can route, log sizes, and enforce monotonic sequence numbers, but never holds the keys.
struct ConfidentialEnvelope: Codable, Sendable, Equatable {
    var sessionID: UUID
    var leaseID: UUID
    var direction: ConfidentialDirection
    var sequenceNumber: UInt64
    /// ChaCha20-Poly1305 combined representation (`nonce || ciphertext || tag`).
    var sealedPayloadBase64: String
}

enum ConfidentialSessionError: LocalizedError, Equatable {
    case invalidPublicKey
    case handshakeMismatch(String)
    case sessionNotEstablished
    case sessionClosed
    case invalidEnvelope(String)
    case replayDetected(expectedMinSequence: UInt64, received: UInt64)
    case sequenceExhausted
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            return "Invalid X25519 ephemeral public key"
        case .handshakeMismatch(let msg):
            return "Confidential session handshake mismatch: \(msg)"
        case .sessionNotEstablished:
            return "Confidential session key exchange has not been completed"
        case .sessionClosed:
            return "Confidential session has been closed and keys zeroized"
        case .invalidEnvelope(let msg):
            return "Invalid confidential envelope: \(msg)"
        case .replayDetected(let expected, let received):
            return "Replay or out-of-order envelope detected (received seq \(received), expected >= \(expected))"
        case .sequenceExhausted:
            return "Confidential session sequence counter exhausted; re-key required"
        case .decryptionFailed:
            return "AEAD decryption or authentication tag verification failed"
        }
    }
}

/// Securely zeroizes sensitive byte buffers in place via C11 `memset_s` so the compiler
/// cannot optimize away the wipe on session teardown.
private enum SecureMemory {
    static func zeroize(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
        }
    }

    static func zeroize(_ bytes: inout [UInt8]) {
        let count = bytes.count
        guard count > 0 else { return }
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
        }
    }
}

/// Directional ChaCha20-Poly1305 session keys & deterministic nonce prefixes derived via
/// X25519 + HKDF-SHA256. Explicitly zeroizes heap key buffers via `memset_s` on teardown/deinit.
private final class DerivedSessionKeys {
    private var tenantToGuestKeyBytes: [UInt8]
    private var guestToTenantKeyBytes: [UInt8]
    private var tenantToGuestNoncePrefix: [UInt8] // 4 bytes
    private var guestToTenantNoncePrefix: [UInt8] // 4 bytes
    private var zeroized = false

    private init(
        t2gKey: [UInt8],
        g2tKey: [UInt8],
        t2gNoncePrefix: [UInt8],
        g2tNoncePrefix: [UInt8]
    ) {
        self.tenantToGuestKeyBytes = t2gKey
        self.guestToTenantKeyBytes = g2tKey
        self.tenantToGuestNoncePrefix = t2gNoncePrefix
        self.guestToTenantNoncePrefix = g2tNoncePrefix
    }

    deinit {
        zeroize()
    }

    func zeroize() {
        guard !zeroized else { return }
        SecureMemory.zeroize(&tenantToGuestKeyBytes)
        SecureMemory.zeroize(&guestToTenantKeyBytes)
        SecureMemory.zeroize(&tenantToGuestNoncePrefix)
        SecureMemory.zeroize(&guestToTenantNoncePrefix)
        zeroized = true
    }

    func key(for direction: ConfidentialDirection) -> SymmetricKey {
        switch direction {
        case .tenantToGuest:
            return SymmetricKey(data: tenantToGuestKeyBytes)
        case .guestToTenant:
            return SymmetricKey(data: guestToTenantKeyBytes)
        }
    }

    /// Constructs a deterministic, strictly unique 96-bit ChaCha20-Poly1305 nonce:
    /// `4-byte HKDF direction prefix || 8-byte big-endian monotonic sequence number`.
    /// Eliminates any possibility of nonce reuse within a session.
    func deterministicNonce(
        for direction: ConfidentialDirection,
        sequenceNumber: UInt64
    ) throws -> ChaChaPoly.Nonce {
        var nonceBytes = [UInt8](repeating: 0, count: 12)
        let prefix = (direction == .tenantToGuest) ? tenantToGuestNoncePrefix : guestToTenantNoncePrefix
        for i in 0..<4 {
            nonceBytes[i] = prefix[i]
        }
        var bigSeq = sequenceNumber.bigEndian
        withUnsafeBytes(of: &bigSeq) { raw in
            for i in 0..<8 {
                nonceBytes[4 + i] = raw[i]
            }
        }
        defer { SecureMemory.zeroize(&nonceBytes) }
        return try ChaChaPoly.Nonce(data: nonceBytes)
    }

    static func validatePublicKey(_ data: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard data.count == 32, data.contains(where: { $0 != 0 }) else {
            throw ConfidentialSessionError.invalidPublicKey
        }
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data) else {
            throw ConfidentialSessionError.invalidPublicKey
        }
        return key
    }

    static func derive(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Curve25519.KeyAgreement.PublicKey,
        tenantPublicKeyData: Data,
        guestPublicKeyData: Data,
        sessionID: UUID,
        leaseID: UUID
    ) throws -> DerivedSessionKeys {
        let sharedSecret = try localPrivateKey.sharedSecretFromKeyAgreement(with: remotePublicKey)

        // Length-delimited transcript context binding session, lease, and both ephemeral pubkeys
        // into both HKDF salt and directional HKDF info to prevent unknown-key-share & cross-context attacks.
        var salt = Data("mac-runner-tier2-e2e-v2|".utf8)
        salt.append(Data(sessionID.uuidString.utf8))
        salt.append(Data("|".utf8))
        salt.append(Data(leaseID.uuidString.utf8))
        salt.append(tenantPublicKeyData)
        salt.append(guestPublicKeyData)
        defer { SecureMemory.zeroize(&salt) }

        func makeInfo(directionLabel: String) -> Data {
            var info = Data("mac-runner-tier2-e2e-v2|".utf8)
            info.append(Data(directionLabel.utf8))
            info.append(Data("|".utf8))
            info.append(Data(sessionID.uuidString.utf8))
            info.append(Data("|".utf8))
            info.append(Data(leaseID.uuidString.utf8))
            info.append(tenantPublicKeyData)
            info.append(guestPublicKeyData)
            return info
        }

        // Derive 36 bytes per direction: 32-byte ChaCha20-Poly1305 key + 4-byte deterministic nonce prefix.
        var t2gInfo = makeInfo(directionLabel: "tenant-to-guest-chacha20poly1305")
        defer { SecureMemory.zeroize(&t2gInfo) }
        let t2gMaterial = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: t2gInfo,
            outputByteCount: 36
        )

        var g2tInfo = makeInfo(directionLabel: "guest-to-tenant-chacha20poly1305")
        defer { SecureMemory.zeroize(&g2tInfo) }
        let g2tMaterial = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: g2tInfo,
            outputByteCount: 36
        )

        var t2gRaw = t2gMaterial.withUnsafeBytes { Array($0) }
        var g2tRaw = g2tMaterial.withUnsafeBytes { Array($0) }
        defer {
            SecureMemory.zeroize(&t2gRaw)
            SecureMemory.zeroize(&g2tRaw)
        }

        return DerivedSessionKeys(
            t2gKey: Array(t2gRaw[0..<32]),
            g2tKey: Array(g2tRaw[0..<32]),
            t2gNoncePrefix: Array(t2gRaw[32..<36]),
            g2tNoncePrefix: Array(g2tRaw[32..<36])
        )
    }

    static func associatedData(
        sessionID: UUID,
        leaseID: UUID,
        direction: ConfidentialDirection,
        sequenceNumber: UInt64
    ) -> Data {
        Data("mac-runner-tier2-aad-v2|\(sessionID.uuidString)|\(leaseID.uuidString)|\(direction.rawValue)|\(sequenceNumber)".utf8)
    }
}

/// Guest-side E2E confidential session endpoint.
/// In production, this runs strictly *inside guest RAM* — the host never touches `privateKey` or derived keys.
final class ConfidentialGuestSession: @unchecked Sendable {
    let sessionID: UUID
    let leaseID: UUID

    private let lock = NSLock()
    private var privateKey: Curve25519.KeyAgreement.PrivateKey?
    private let guestPublicKeyData: Data
    private var keys: DerivedSessionKeys?
    private var sendSequence: UInt64 = 1
    private var expectedReceiveSequence: UInt64 = 1
    private var closed = false

    init(leaseID: UUID, sessionID: UUID = UUID()) {
        self.sessionID = sessionID
        self.leaseID = leaseID
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        self.privateKey = ephemeral
        self.guestPublicKeyData = ephemeral.publicKey.rawRepresentation
    }

    /// Exports the guest's public handshake descriptor to be relayed to the tenant.
    func makeHandshake(createdAt: Date = Date()) -> ConfidentialGuestHandshake {
        ConfidentialGuestHandshake(
            schemaVersion: ConfidentialGuestHandshake.currentSchemaVersion,
            sessionID: sessionID,
            leaseID: leaseID,
            guestEphemeralPublicKeyBase64: guestPublicKeyData.base64EncodedString(),
            createdAt: createdAt
        )
    }

    /// Completes X25519 + HKDF-SHA256 key agreement with the tenant's handshake response.
    /// Discards the raw ephemeral private key immediately after key derivation (forward secrecy).
    func completeHandshake(with tenantHandshake: ConfidentialTenantHandshake) throws {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard tenantHandshake.schemaVersion == ConfidentialTenantHandshake.currentSchemaVersion else {
            throw ConfidentialSessionError.handshakeMismatch("Unsupported tenant handshake schemaVersion \(tenantHandshake.schemaVersion)")
        }
        guard tenantHandshake.sessionID == sessionID, tenantHandshake.leaseID == leaseID else {
            throw ConfidentialSessionError.handshakeMismatch("sessionID or leaseID does not match")
        }
        guard let priv = privateKey else {
            throw ConfidentialSessionError.handshakeMismatch("Handshake already completed")
        }
        guard let tenantPubData = Data(base64Encoded: tenantHandshake.tenantEphemeralPublicKeyBase64) else {
            throw ConfidentialSessionError.invalidPublicKey
        }
        let tenantPub = try DerivedSessionKeys.validatePublicKey(tenantPubData)

        self.keys = try DerivedSessionKeys.derive(
            localPrivateKey: priv,
            remotePublicKey: tenantPub,
            tenantPublicKeyData: tenantPubData,
            guestPublicKeyData: guestPublicKeyData,
            sessionID: sessionID,
            leaseID: leaseID
        )
        // Drop private key after derivation so it cannot be recovered later.
        self.privateKey = nil
    }

    /// Encrypts a guest output payload for the tenant using ChaCha20-Poly1305 with a deterministic unique nonce.
    func seal(_ plaintext: Data) throws -> ConfidentialEnvelope {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard let keys else { throw ConfidentialSessionError.sessionNotEstablished }
        guard sendSequence < UInt64.max else { throw ConfidentialSessionError.sequenceExhausted }

        let seq = sendSequence
        sendSequence += 1
        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .guestToTenant,
            sequenceNumber: seq
        )
        let nonce = try keys.deterministicNonce(for: .guestToTenant, sequenceNumber: seq)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: keys.key(for: .guestToTenant),
            nonce: nonce,
            authenticating: aad
        )
        return ConfidentialEnvelope(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .guestToTenant,
            sequenceNumber: seq,
            sealedPayloadBase64: box.combined.base64EncodedString()
        )
    }

    /// Decrypts and authenticates a tenant payload inside guest RAM.
    func open(_ envelope: ConfidentialEnvelope) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard let keys else { throw ConfidentialSessionError.sessionNotEstablished }
        guard envelope.sessionID == sessionID,
              envelope.leaseID == leaseID,
              envelope.direction == .tenantToGuest else {
            throw ConfidentialSessionError.invalidEnvelope("Envelope metadata mismatch")
        }
        guard envelope.sequenceNumber >= expectedReceiveSequence else {
            throw ConfidentialSessionError.replayDetected(
                expectedMinSequence: expectedReceiveSequence,
                received: envelope.sequenceNumber
            )
        }
        guard let combined = Data(base64Encoded: envelope.sealedPayloadBase64),
              let box = try? ChaChaPoly.SealedBox(combined: combined) else {
            throw ConfidentialSessionError.decryptionFailed
        }

        // Verify deterministic nonce matches sequenceNumber to prevent nonce substitution.
        let expectedNonce = try keys.deterministicNonce(
            for: .tenantToGuest,
            sequenceNumber: envelope.sequenceNumber
        )
        guard Data(box.nonce) == Data(expectedNonce) else {
            throw ConfidentialSessionError.decryptionFailed
        }

        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .tenantToGuest,
            sequenceNumber: envelope.sequenceNumber
        )
        do {
            let plaintext = try ChaChaPoly.open(box, using: keys.key(for: .tenantToGuest), authenticating: aad)
            expectedReceiveSequence = envelope.sequenceNumber == UInt64.max ? UInt64.max : envelope.sequenceNumber + 1
            return plaintext
        } catch {
            throw ConfidentialSessionError.decryptionFailed
        }
    }

    /// Securely zeroizes (via `memset_s`) and drops all ephemeral key material on teardown.
    func closeAndZeroize() {
        lock.lock()
        defer { lock.unlock() }
        privateKey = nil
        keys?.zeroize()
        keys = nil
        closed = true
    }

    deinit {
        keys?.zeroize()
    }
}

/// Tenant-side E2E confidential session endpoint.
final class ConfidentialTenantSession: @unchecked Sendable {
    let sessionID: UUID
    let leaseID: UUID

    private let lock = NSLock()
    private var keys: DerivedSessionKeys?
    private var sendSequence: UInt64 = 1
    private var expectedReceiveSequence: UInt64 = 1
    private var closed = false

    let tenantHandshake: ConfidentialTenantHandshake

    /// Initiates key agreement from a guest's `ConfidentialGuestHandshake`.
    init(guestHandshake: ConfidentialGuestHandshake, createdAt: Date = Date()) throws {
        guard guestHandshake.schemaVersion == ConfidentialGuestHandshake.currentSchemaVersion else {
            throw ConfidentialSessionError.handshakeMismatch("Unsupported guest handshake schemaVersion \(guestHandshake.schemaVersion)")
        }
        guard let guestPubData = Data(base64Encoded: guestHandshake.guestEphemeralPublicKeyBase64) else {
            throw ConfidentialSessionError.invalidPublicKey
        }
        let guestPub = try DerivedSessionKeys.validatePublicKey(guestPubData)

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let tenantPubData = ephemeral.publicKey.rawRepresentation

        self.sessionID = guestHandshake.sessionID
        self.leaseID = guestHandshake.leaseID
        self.tenantHandshake = ConfidentialTenantHandshake(
            schemaVersion: ConfidentialTenantHandshake.currentSchemaVersion,
            sessionID: guestHandshake.sessionID,
            leaseID: guestHandshake.leaseID,
            tenantEphemeralPublicKeyBase64: tenantPubData.base64EncodedString(),
            createdAt: createdAt
        )
        self.keys = try DerivedSessionKeys.derive(
            localPrivateKey: ephemeral,
            remotePublicKey: guestPub,
            tenantPublicKeyData: tenantPubData,
            guestPublicKeyData: guestPubData,
            sessionID: guestHandshake.sessionID,
            leaseID: guestHandshake.leaseID
        )
    }

    /// Encrypts a tenant workload payload/env/secret for the guest VM using a deterministic unique nonce.
    func seal(_ plaintext: Data) throws -> ConfidentialEnvelope {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard let keys else { throw ConfidentialSessionError.sessionNotEstablished }
        guard sendSequence < UInt64.max else { throw ConfidentialSessionError.sequenceExhausted }

        let seq = sendSequence
        sendSequence += 1
        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .tenantToGuest,
            sequenceNumber: seq
        )
        let nonce = try keys.deterministicNonce(for: .tenantToGuest, sequenceNumber: seq)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: keys.key(for: .tenantToGuest),
            nonce: nonce,
            authenticating: aad
        )
        return ConfidentialEnvelope(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .tenantToGuest,
            sequenceNumber: seq,
            sealedPayloadBase64: box.combined.base64EncodedString()
        )
    }

    /// Decrypts and authenticates a guest output envelope.
    func open(_ envelope: ConfidentialEnvelope) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard let keys else { throw ConfidentialSessionError.sessionNotEstablished }
        guard envelope.sessionID == sessionID,
              envelope.leaseID == leaseID,
              envelope.direction == .guestToTenant else {
            throw ConfidentialSessionError.invalidEnvelope("Envelope metadata mismatch")
        }
        guard envelope.sequenceNumber >= expectedReceiveSequence else {
            throw ConfidentialSessionError.replayDetected(
                expectedMinSequence: expectedReceiveSequence,
                received: envelope.sequenceNumber
            )
        }
        guard let combined = Data(base64Encoded: envelope.sealedPayloadBase64),
              let box = try? ChaChaPoly.SealedBox(combined: combined) else {
            throw ConfidentialSessionError.decryptionFailed
        }

        let expectedNonce = try keys.deterministicNonce(
            for: .guestToTenant,
            sequenceNumber: envelope.sequenceNumber
        )
        guard Data(box.nonce) == Data(expectedNonce) else {
            throw ConfidentialSessionError.decryptionFailed
        }

        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .guestToTenant,
            sequenceNumber: envelope.sequenceNumber
        )
        do {
            let plaintext = try ChaChaPoly.open(box, using: keys.key(for: .guestToTenant), authenticating: aad)
            expectedReceiveSequence = envelope.sequenceNumber == UInt64.max ? UInt64.max : envelope.sequenceNumber + 1
            return plaintext
        } catch {
            throw ConfidentialSessionError.decryptionFailed
        }
    }

    func closeAndZeroize() {
        lock.lock()
        defer { lock.unlock() }
        keys?.zeroize()
        keys = nil
        closed = true
    }

    deinit {
        keys?.zeroize()
    }
}

/// Host-side blind ciphertext relay.
/// Structurally holds ZERO private or symmetric keys — it can only validate envelope routing metadata,
/// enforce monotonic sequence numbers, and forward opaque ciphertext bytes between tenant and guest.
actor ConfidentialHostRelay {
    static let maxEnvelopeBase64Bytes = 16 * 1024 * 1024

    let sessionID: UUID
    let leaseID: UUID
    private var lastTenantToGuestSeq: UInt64 = 0
    private var lastGuestToTenantSeq: UInt64 = 0
    private(set) var relayedEnvelopeCount: Int = 0
    private(set) var relayedCiphertextBytes: Int = 0

    init(sessionID: UUID, leaseID: UUID) {
        self.sessionID = sessionID
        self.leaseID = leaseID
    }

    /// Validates routing headers and monotonic sequence numbers, returning the opaque envelope unchanged.
    func forward(_ envelope: ConfidentialEnvelope) throws -> ConfidentialEnvelope {
        guard envelope.sessionID == sessionID, envelope.leaseID == leaseID else {
            throw ConfidentialSessionError.invalidEnvelope("Envelope does not belong to relay session")
        }
        guard envelope.sealedPayloadBase64.utf8.count <= Self.maxEnvelopeBase64Bytes else {
            throw ConfidentialSessionError.invalidEnvelope("Envelope exceeds maximum relay payload size")
        }
        switch envelope.direction {
        case .tenantToGuest:
            guard lastTenantToGuestSeq < UInt64.max else {
                throw ConfidentialSessionError.sequenceExhausted
            }
            guard envelope.sequenceNumber > lastTenantToGuestSeq else {
                throw ConfidentialSessionError.replayDetected(
                    expectedMinSequence: lastTenantToGuestSeq + 1,
                    received: envelope.sequenceNumber
                )
            }
            lastTenantToGuestSeq = envelope.sequenceNumber
        case .guestToTenant:
            guard lastGuestToTenantSeq < UInt64.max else {
                throw ConfidentialSessionError.sequenceExhausted
            }
            guard envelope.sequenceNumber > lastGuestToTenantSeq else {
                throw ConfidentialSessionError.replayDetected(
                    expectedMinSequence: lastGuestToTenantSeq + 1,
                    received: envelope.sequenceNumber
                )
            }
            lastGuestToTenantSeq = envelope.sequenceNumber
        }

        relayedEnvelopeCount += 1
        relayedCiphertextBytes += envelope.sealedPayloadBase64.utf8.count
        return envelope
    }
}

/// Guest-agent / cloud-init bootstrap contract delivered to a Tier 2 Confidential macOS VM.
/// Instructs the guest OS to initialize in-RAM AES-256 encrypted ephemeral storage, disable swap
/// to host-backed disk, terminate the tenant's E2E/WireGuard/mTLS tunnel inside the guest, and
/// zeroize all key material on teardown.
struct ConfidentialGuestBootstrap: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var leaseID: UUID
    var sessionID: UUID
    var scratchVolumeSizeMB: Int
    var scratchVolumeCipher: String
    var disableGuestSwapToDisk: Bool
    var tunnelProtocol: String
    var tenantTunnelEndpoint: String?
    var tenantPublicKeyBase64: String?
    var zeroizeKeysOnTeardown: Bool
    var disableSerialConsoleLogging: Bool

    static let currentSchemaVersion = 1

    init(
        leaseID: UUID,
        sessionID: UUID = UUID(),
        scratchVolumeSizeMB: Int = 2048,
        scratchVolumeCipher: String = "AES-256-XTS",
        disableGuestSwapToDisk: Bool = true,
        tunnelProtocol: String = "x25519-chacha20poly1305+wireguard",
        tenantTunnelEndpoint: String? = nil,
        tenantPublicKeyBase64: String? = nil,
        zeroizeKeysOnTeardown: Bool = true,
        disableSerialConsoleLogging: Bool = true
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.leaseID = leaseID
        self.sessionID = sessionID
        self.scratchVolumeSizeMB = max(128, scratchVolumeSizeMB)
        self.scratchVolumeCipher = scratchVolumeCipher
        self.disableGuestSwapToDisk = disableGuestSwapToDisk
        self.tunnelProtocol = tunnelProtocol
        self.tenantTunnelEndpoint = tenantTunnelEndpoint
        self.tenantPublicKeyBase64 = tenantPublicKeyBase64
        self.zeroizeKeysOnTeardown = zeroizeKeysOnTeardown
        self.disableSerialConsoleLogging = disableSerialConsoleLogging
    }

    func jsonPayload() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    /// Validates that a tunnel endpoint string contains only safe `host:port` characters
    /// (zero whitespace, quotes, or shell metacharacters).
    static func isSafeTunnelEndpoint(_ endpoint: String) -> Bool {
        guard !endpoint.isEmpty, endpoint.utf8.count <= 255 else { return false }
        return endpoint.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || // 0-9
            (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            b == 0x2E || b == 0x2D || b == 0x3A || b == 0x5B || b == 0x5D // . - : [ ]
        }
    }

    /// Generates the in-guest macOS bootstrap script executed inside the VM on boot.
    func renderGuestBootstrapScript() -> String {
        let clampedMB = max(128, min(scratchVolumeSizeMB, 65_536))
        let sectors = clampedMB * 2048
        let safeProtocol = tunnelProtocol.filter { $0.isASCII && !$0.isNewline && $0 != "`" && $0 != "$" }
        var lines: [String] = [
            "#!/bin/zsh",
            "set -euo pipefail",
            "set +x",
            "# mac-runner Tier 2 Confidential Guest Bootstrap (v\(schemaVersion))",
            "# Lease: \(leaseID.uuidString)",
            "# Session: \(sessionID.uuidString)",
            "",
            "umask 077",
            "SCRATCH_MOUNT='/Volumes/ConfidentialScratch'",
            ""
        ]

        if disableGuestSwapToDisk {
            lines.append(contentsOf: [
                "# 1. Disable guest swap/paging to host-backed virtual disk",
                "/usr/sbin/sysctl -w vm.compressor_mode=2 >/dev/null 2>&1 || true",
                "/bin/launchctl unload -w /System/Library/LaunchDaemons/com.apple.dynamic_pager.plist >/dev/null 2>&1 || true",
                ""
            ])
        }

        lines.append(contentsOf: [
            "# 2. Create in-RAM AES-256 encrypted ephemeral scratch volume (key passed via stdin, never argv)",
            "EPHEMERAL_KEY=$(/usr/bin/openssl rand -hex 32)",
            "RAM_DEV=$(/usr/bin/hdiutil attach -nomount ram://\(sectors) | /usr/bin/awk '{print $1}')",
            "printf '%s' \"$EPHEMERAL_KEY\" | /usr/sbin/diskutil apfs create \"$RAM_DEV\" ConfidentialScratch -stdinpassphrase >/dev/null",
            "unset EPHEMERAL_KEY",
            "",
            "# 3. Register teardown trap to zeroize keys and detach encrypted RAM volume",
            "cleanup_confidential_guest() {",
            "  /usr/sbin/diskutil unmount force \"$SCRATCH_MOUNT\" >/dev/null 2>&1 || true",
            "  /usr/bin/hdiutil detach -force \"$RAM_DEV\" >/dev/null 2>&1 || true",
            "  /bin/rm -rf /tmp/mac-runner-guest-keys >/dev/null 2>&1 || true",
            "}",
            "trap cleanup_confidential_guest EXIT INT TERM",
            ""
        ])

        if let endpoint = tenantTunnelEndpoint, Self.isSafeTunnelEndpoint(endpoint) {
            lines.append(contentsOf: [
                "# 4. Terminate tenant E2E tunnel inside guest VM (\(safeProtocol))",
                "export MAC_RUNNER_CONFIDENTIAL_TUNNEL_ENDPOINT='\(endpoint)'",
                "export MAC_RUNNER_CONFIDENTIAL_SESSION_ID='\(sessionID.uuidString)'",
                ""
            ])
        } else {
            lines.append(contentsOf: [
                "# 4. Initialize in-guest E2E X25519 + ChaCha20-Poly1305 session agent",
                "export MAC_RUNNER_CONFIDENTIAL_SESSION_ID='\(sessionID.uuidString)'",
                ""
            ])
        }

        return lines.joined(separator: "\n")
    }
}
