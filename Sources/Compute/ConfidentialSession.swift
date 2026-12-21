import CryptoKit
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
        case .decryptionFailed:
            return "AEAD decryption or authentication tag verification failed"
        }
    }
}

/// Directional ChaCha20-Poly1305 session keys derived via X25519 + HKDF-SHA256.
private struct DerivedSessionKeys {
    var tenantToGuestKey: SymmetricKey
    var guestToTenantKey: SymmetricKey

    static func derive(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Curve25519.KeyAgreement.PublicKey,
        tenantPublicKeyData: Data,
        guestPublicKeyData: Data,
        sessionID: UUID,
        leaseID: UUID
    ) throws -> DerivedSessionKeys {
        let sharedSecret = try localPrivateKey.sharedSecretFromKeyAgreement(with: remotePublicKey)

        // Bind salt to session + lease + both ephemeral public keys to prevent unknown-key-share attacks.
        var salt = Data("mac-runner-tier2-e2e-v1|".utf8)
        salt.append(Data(sessionID.uuidString.utf8))
        salt.append(Data("|".utf8))
        salt.append(Data(leaseID.uuidString.utf8))
        salt.append(tenantPublicKeyData)
        salt.append(guestPublicKeyData)

        let t2g = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("tenant-to-guest-chacha20poly1305".utf8),
            outputByteCount: 32
        )
        let g2t = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("guest-to-tenant-chacha20poly1305".utf8),
            outputByteCount: 32
        )
        return DerivedSessionKeys(tenantToGuestKey: t2g, guestToTenantKey: g2t)
    }

    static func associatedData(
        sessionID: UUID,
        leaseID: UUID,
        direction: ConfidentialDirection,
        sequenceNumber: UInt64
    ) -> Data {
        Data("\(sessionID.uuidString)|\(leaseID.uuidString)|\(direction.rawValue)|\(sequenceNumber)".utf8)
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
        guard tenantHandshake.sessionID == sessionID, tenantHandshake.leaseID == leaseID else {
            throw ConfidentialSessionError.handshakeMismatch("sessionID or leaseID does not match")
        }
        guard let priv = privateKey else {
            throw ConfidentialSessionError.handshakeMismatch("Handshake already completed")
        }
        guard let tenantPubData = Data(base64Encoded: tenantHandshake.tenantEphemeralPublicKeyBase64),
              let tenantPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: tenantPubData) else {
            throw ConfidentialSessionError.invalidPublicKey
        }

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

    /// Encrypts a guest output payload for the tenant using ChaCha20-Poly1305.
    func seal(_ plaintext: Data) throws -> ConfidentialEnvelope {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard let keys else { throw ConfidentialSessionError.sessionNotEstablished }

        let seq = sendSequence
        sendSequence += 1
        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .guestToTenant,
            sequenceNumber: seq
        )
        let box = try ChaChaPoly.seal(plaintext, using: keys.guestToTenantKey, authenticating: aad)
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

        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .tenantToGuest,
            sequenceNumber: envelope.sequenceNumber
        )
        do {
            let plaintext = try ChaChaPoly.open(box, using: keys.tenantToGuestKey, authenticating: aad)
            expectedReceiveSequence = envelope.sequenceNumber + 1
            return plaintext
        } catch {
            throw ConfidentialSessionError.decryptionFailed
        }
    }

    /// Drops all ephemeral key material on teardown.
    func closeAndZeroize() {
        lock.lock()
        defer { lock.unlock() }
        privateKey = nil
        keys = nil
        closed = true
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
        guard let guestPubData = Data(base64Encoded: guestHandshake.guestEphemeralPublicKeyBase64),
              let guestPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: guestPubData) else {
            throw ConfidentialSessionError.invalidPublicKey
        }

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

    /// Encrypts a tenant workload payload/env/secret for the guest VM.
    func seal(_ plaintext: Data) throws -> ConfidentialEnvelope {
        lock.lock()
        defer { lock.unlock() }

        guard !closed else { throw ConfidentialSessionError.sessionClosed }
        guard let keys else { throw ConfidentialSessionError.sessionNotEstablished }

        let seq = sendSequence
        sendSequence += 1
        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .tenantToGuest,
            sequenceNumber: seq
        )
        let box = try ChaChaPoly.seal(plaintext, using: keys.tenantToGuestKey, authenticating: aad)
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

        let aad = DerivedSessionKeys.associatedData(
            sessionID: sessionID,
            leaseID: leaseID,
            direction: .guestToTenant,
            sequenceNumber: envelope.sequenceNumber
        )
        do {
            let plaintext = try ChaChaPoly.open(box, using: keys.guestToTenantKey, authenticating: aad)
            expectedReceiveSequence = envelope.sequenceNumber + 1
            return plaintext
        } catch {
            throw ConfidentialSessionError.decryptionFailed
        }
    }

    func closeAndZeroize() {
        lock.lock()
        defer { lock.unlock() }
        keys = nil
        closed = true
    }
}

/// Host-side blind ciphertext relay.
/// Structurally holds ZERO private or symmetric keys — it can only validate envelope routing metadata,
/// enforce monotonic sequence numbers, and forward opaque ciphertext bytes between tenant and guest.
actor ConfidentialHostRelay {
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
        switch envelope.direction {
        case .tenantToGuest:
            guard envelope.sequenceNumber > lastTenantToGuestSeq else {
                throw ConfidentialSessionError.replayDetected(
                    expectedMinSequence: lastTenantToGuestSeq + 1,
                    received: envelope.sequenceNumber
                )
            }
            lastTenantToGuestSeq = envelope.sequenceNumber
        case .guestToTenant:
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

    /// Generates the in-guest macOS bootstrap script executed inside the VM on boot.
    func renderGuestBootstrapScript() -> String {
        let sectors = scratchVolumeSizeMB * 2048
        var lines: [String] = [
            "#!/bin/zsh",
            "set -euo pipefail",
            "# mac-runner Tier 2 Confidential Guest Bootstrap (v\(schemaVersion))",
            "# Lease: \(leaseID.uuidString)",
            "# Session: \(sessionID.uuidString)",
            "",
            "umask 077",
            "SCRATCH_MOUNT=\"/Volumes/ConfidentialScratch\"",
            ""
        ]

        if disableGuestSwapToDisk {
            lines.append(contentsOf: [
                "# 1. Disable guest swap/paging to host-backed virtual disk",
                "sysctl -w vm.compressor_mode=2 >/dev/null 2>&1 || true",
                "launchctl unload -w /System/Library/LaunchDaemons/com.apple.dynamic_pager.plist >/dev/null 2>&1 || true",
                ""
            ])
        }

        lines.append(contentsOf: [
            "# 2. Create in-RAM AES-256 encrypted ephemeral scratch volume (key held solely in guest RAM)",
            "EPHEMERAL_KEY=$(openssl rand -hex 32)",
            "RAM_DEV=$(hdiutil attach -nomount ram://\(sectors) | awk '{print $1}')",
            "diskutil apfs create \"$RAM_DEV\" ConfidentialScratch -passphrase \"$EPHEMERAL_KEY\" >/dev/null",
            "unset EPHEMERAL_KEY",
            "",
            "# 3. Register teardown trap to zeroize keys and detach encrypted RAM volume",
            "cleanup_confidential_guest() {",
            "  diskutil unmount force \"$SCRATCH_MOUNT\" >/dev/null 2>&1 || true",
            "  hdiutil detach -force \"$RAM_DEV\" >/dev/null 2>&1 || true",
            "  rm -rf /tmp/mac-runner-guest-keys >/dev/null 2>&1 || true",
            "}",
            "trap cleanup_confidential_guest EXIT INT TERM",
            ""
        ])

        if let endpoint = tenantTunnelEndpoint, !endpoint.isEmpty {
            lines.append(contentsOf: [
                "# 4. Terminate tenant E2E tunnel inside guest VM (\(tunnelProtocol))",
                "export MAC_RUNNER_CONFIDENTIAL_TUNNEL_ENDPOINT=\"\(endpoint)\"",
                "export MAC_RUNNER_CONFIDENTIAL_SESSION_ID=\"\(sessionID.uuidString)\"",
                ""
            ])
        } else {
            lines.append(contentsOf: [
                "# 4. Initialize in-guest E2E X25519 + ChaCha20-Poly1305 session agent",
                "export MAC_RUNNER_CONFIDENTIAL_SESSION_ID=\"\(sessionID.uuidString)\"",
                ""
            ])
        }

        return lines.joined(separator: "\n")
    }
}
