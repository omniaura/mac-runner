import CryptoKit
import Darwin
import Foundation
import IOKit
import Security

/// Compute node security tier enforced at lease admission and advertised in `AttestationReport`.
enum SecurityTier: String, Codable, Sendable, Equatable, CaseIterable, Comparable {
    /// Standard multi-tenant isolation (Tier 1): APFS CoW ephemeral VMs, no host mounts, pf isolation.
    case tier1Standard = "tier1"
    /// Confidential Apple Silicon isolation (Tier 2): SIP + SSV + Full Security + Hardened Runtime
    /// (no `get-task-allow`) + anti-tamper (`P_TRACED`/`PT_DENY_ATTACH`) + Secure Enclave key +
    /// zero host inspection surfaces + in-guest E2E encrypted session & storage.
    case tier2Confidential = "tier2"
    /// Strict Enterprise / Colo Confidential (Tier 2 + MDM): all of `tier2Confidential` plus
    /// Apple Business Manager / ADE supervision, valid Managed Device Attestation X.509 chain,
    /// and pinned Developer ID Team ID.
    case tier2StrictMDM = "tier2-mdm"

    var rank: Int {
        switch self {
        case .tier1Standard: return 1
        case .tier2Confidential: return 2
        case .tier2StrictMDM: return 3
        }
    }

    static func < (lhs: SecurityTier, rhs: SecurityTier) -> Bool {
        lhs.rank < rhs.rank
    }

    var displayName: String {
        switch self {
        case .tier1Standard: return "Tier 1 (Standard)"
        case .tier2Confidential: return "Tier 2 (Confidential)"
        case .tier2StrictMDM: return "Tier 2 Strict (MDM)"
        }
    }

    /// Parses CLI / config values: `1`, `tier1`, `2`, `tier2`, `2-mdm`, `tier2-mdm`.
    init?(cliValue: String) {
        switch cliValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "tier1", "tier1-standard", "standard":
            self = .tier1Standard
        case "2", "tier2", "tier2-confidential", "confidential":
            self = .tier2Confidential
        case "2-mdm", "tier2-mdm", "tier2-strict-mdm", "strict-mdm":
            self = .tier2StrictMDM
        default:
            return nil
        }
    }
}

/// System Integrity Protection (SIP) status inspected directly via Darwin `csr_get_active_config`
/// and cross-checked with `csrutil status`.
struct SIPStatus: Codable, Sendable, Equatable {
    var isEnabled: Bool
    /// Raw kernel bitmask from `csr_get_active_config` (`0` = strictly enabled, zero flags relaxed).
    var rawConfig: UInt32?
    /// Human-readable names of any relaxed CSR bits present in `rawConfig`.
    var relaxedFlags: [String]
    /// Raw trimmed output from `csrutil status`, if available.
    var csrutilOutput: String?
    /// Verification source (e.g. `csr_get_active_config+csrutil`).
    var source: String

    /// Strict Tier 2 requirement: SIP enabled AND raw kernel config == 0 AND no relaxed flags.
    var isStrictlyEnabled: Bool {
        isEnabled && rawConfig == 0 && relaxedFlags.isEmpty
    }

    /// Decodes known Apple Darwin `csr_config_t` relaxation bits.
    static func decodeRelaxedFlags(_ config: UInt32) -> [String] {
        let bits: [(UInt32, String)] = [
            (0x0001, "CSR_ALLOW_UNTRUSTED_KEXTS"),
            (0x0002, "CSR_ALLOW_UNRESTRICTED_FS"),
            (0x0004, "CSR_ALLOW_TASK_FOR_PID"),
            (0x0008, "CSR_ALLOW_KERNEL_DEBUGGER"),
            (0x0010, "CSR_ALLOW_APPLE_INTERNAL"),
            (0x0020, "CSR_ALLOW_UNRESTRICTED_DTRACE"),
            (0x0040, "CSR_ALLOW_UNRESTRICTED_NVRAM"),
            (0x0080, "CSR_ALLOW_DEVICE_CONFIGURATION"),
            (0x0100, "CSR_ALLOW_ANY_RECOVERY_OS"),
            (0x0200, "CSR_ALLOW_UNAPPROVED_KEXTS"),
            (0x0400, "CSR_ALLOW_EXECUTABLE_POLICY_OVERRIDE"),
            (0x0800, "CSR_ALLOW_UNAUTHENTICATED_ROOT")
        ]
        var flags: [String] = []
        var knownMask: UInt32 = 0
        for (bit, name) in bits {
            knownMask |= bit
            if (config & bit) != 0 {
                flags.append(name)
            }
        }
        let unknown = config & ~knownMask
        if unknown != 0 {
            flags.append(String(format: "CSR_UNKNOWN_0x%X", unknown))
        }
        return flags
    }
}

/// Signed / Sealed System Volume (SSV) status.
struct SSVStatus: Codable, Sendable, Equatable {
    var authenticatedRootEnabled: Bool
    var rootMountedFromSealedSnapshot: Bool
    var rootMountSource: String?
    var statusOutput: String?

    var isSealed: Bool {
        authenticatedRootEnabled && rootMountedFromSealedSnapshot
    }
}

/// Apple Silicon LocalPolicy / Secure Boot posture.
enum BootSecurityPolicy: String, Codable, Sendable, Equatable {
    case fullSecurity = "full-security"
    case reducedSecurity = "reduced-security"
    case permissiveSecurity = "permissive-security"
    case unreadable = "unreadable"

    /// True if boot security is explicitly downgraded (Reduced or Permissive).
    var isExplicitlyDowngraded: Bool {
        self == .reducedSecurity || self == .permissiveSecurity
    }
}

/// Code signature & Hardened Runtime self-inspection of the running `mac-runner` binary.
struct CodeSignaturePosture: Codable, Sendable, Equatable {
    var isValid: Bool
    var isHardenedRuntime: Bool
    var hasGetTaskAllow: Bool
    var isAdHocSigned: Bool
    var teamIdentifier: String?
    var signingIdentifier: String?
    var binarySHA256: String?
    var executablePath: String?
    var validationError: String?
    /// True if dangerous Hardened Runtime bypass entitlements (`allow-dyld-environment-variables`,
    /// `disable-library-validation`, `allow-unsigned-executable-memory`, `cs.debugger`) are set.
    var hasDangerousDYLDEntitlements: Bool
    /// True when the certificate chain validates against Apple's signing authority (`anchor apple generic`).
    var signingAuthorityValid: Bool
    /// True if any `DYLD_*` dynamic-linker injection variable is present in the live process environment.
    var dyldEnvironmentInjected: Bool

    init(
        isValid: Bool,
        isHardenedRuntime: Bool,
        hasGetTaskAllow: Bool,
        isAdHocSigned: Bool,
        teamIdentifier: String?,
        signingIdentifier: String?,
        binarySHA256: String?,
        executablePath: String?,
        validationError: String?,
        hasDangerousDYLDEntitlements: Bool = false,
        signingAuthorityValid: Bool = true,
        dyldEnvironmentInjected: Bool = false
    ) {
        self.isValid = isValid
        self.isHardenedRuntime = isHardenedRuntime
        self.hasGetTaskAllow = hasGetTaskAllow
        self.isAdHocSigned = isAdHocSigned
        self.teamIdentifier = teamIdentifier
        self.signingIdentifier = signingIdentifier
        self.binarySHA256 = binarySHA256
        self.executablePath = executablePath
        self.validationError = validationError
        self.hasDangerousDYLDEntitlements = hasDangerousDYLDEntitlements
        self.signingAuthorityValid = signingAuthorityValid
        self.dyldEnvironmentInjected = dyldEnvironmentInjected
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isValid = try c.decode(Bool.self, forKey: .isValid)
        isHardenedRuntime = try c.decode(Bool.self, forKey: .isHardenedRuntime)
        hasGetTaskAllow = try c.decode(Bool.self, forKey: .hasGetTaskAllow)
        isAdHocSigned = try c.decode(Bool.self, forKey: .isAdHocSigned)
        teamIdentifier = try c.decodeIfPresent(String.self, forKey: .teamIdentifier)
        signingIdentifier = try c.decodeIfPresent(String.self, forKey: .signingIdentifier)
        binarySHA256 = try c.decodeIfPresent(String.self, forKey: .binarySHA256)
        executablePath = try c.decodeIfPresent(String.self, forKey: .executablePath)
        validationError = try c.decodeIfPresent(String.self, forKey: .validationError)
        hasDangerousDYLDEntitlements = try c.decodeIfPresent(Bool.self, forKey: .hasDangerousDYLDEntitlements) ?? false
        signingAuthorityValid = try c.decodeIfPresent(Bool.self, forKey: .signingAuthorityValid) ?? true
        dyldEnvironmentInjected = try c.decodeIfPresent(Bool.self, forKey: .dyldEnvironmentInjected) ?? false
    }
}

/// Apple MDM / Automated Device Enrollment (ADE/DEP) and Managed Device Attestation posture.
struct MDMPosture: Codable, Sendable, Equatable {
    var isEnrolled: Bool
    var isADESupervised: Bool
    var recoveryLockEnabled: Bool?
    var enrollmentOutput: String?
    var attestationCertificateChainValid: Bool
    var attestationSubjectCommonName: String?
    var attestationLeafSHA256: String?
    var attestationError: String?

    static let unenrolled = MDMPosture(
        isEnrolled: false,
        isADESupervised: false,
        recoveryLockEnabled: nil,
        enrollmentOutput: nil,
        attestationCertificateChainValid: false,
        attestationSubjectCommonName: nil,
        attestationLeafSHA256: nil,
        attestationError: nil
    )
}

/// Result of validating an Apple Enterprise / Managed Device Attestation (ACME) X.509 certificate chain.
struct ManagedDeviceAttestationResult: Codable, Sendable, Equatable {
    var isValid: Bool
    var leafSubjectCommonName: String?
    var leafSHA256: String?
    var chainLength: Int
    var hardwareBindingVerified: Bool
    var errorMessage: String?
}

/// Validates X.509 certificate chains for Apple Enterprise / Managed Device Attestation (ACME).
/// Supports PEM and DER leaf + intermediate + optional pinned root anchor certificates, plus
/// hardware-attestation metadata binding checks (e.g., expected device serial / UDID / common name).
enum ManagedDeviceAttestationVerifier {
    /// Parses one or more X.509 certificates from PEM text (`-----BEGIN CERTIFICATE-----`) or raw DER bytes.
    static func parseCertificates(from data: Data) -> [SecCertificate] {
        if let text = String(data: data, encoding: .utf8),
           text.contains("-----BEGIN CERTIFICATE-----") {
            let blocks = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst()
            var certs: [SecCertificate] = []
            for block in blocks {
                guard let endRange = block.range(of: "-----END CERTIFICATE-----") else { continue }
                let base64 = block[..<endRange.lowerBound]
                    .components(separatedBy: .whitespacesAndNewlines)
                    .joined()
                if let der = Data(base64Encoded: base64),
                   let cert = SecCertificateCreateWithData(nil, der as CFData) {
                    certs.append(cert)
                }
            }
            return certs
        }
        if let cert = SecCertificateCreateWithData(nil, data as CFData) {
            return [cert]
        }
        return []
    }

    /// Evaluates a Managed Device Attestation certificate chain against either pinned root anchors
    /// (required when `strictProductionMode == true`) or the system trust store.
    ///
    /// Security checks enforced:
    /// - Full cryptographic signature chain evaluation via `SecTrustEvaluateWithError`
    /// - Explicit `notBefore` / `notAfter` validity window check on every certificate in the chain
    /// - Explicit Basic Constraints (`CA == true`) check on every non-leaf issuer certificate
    /// - Minimum key strength check on the leaf public key (RSA >= 2048 bits or EC >= 256 bits)
    /// - In `strictProductionMode`: requires pinned root anchors and rejects self-signed single-cert leaf==root chains
    /// - Hardware identifier binding verified against parsed X.509 subject/SAN/extension fields
    static func verifyCertificateChain(
        leafAndIntermediatesData: Data,
        pinnedRootsData: Data? = nil,
        expectedHardwareIdentifier: String? = nil,
        evaluationDate: Date? = nil,
        strictProductionMode: Bool = false
    ) -> ManagedDeviceAttestationResult {
        let chain = parseCertificates(from: leafAndIntermediatesData)
        guard let leaf = chain.first else {
            return ManagedDeviceAttestationResult(
                isValid: false,
                leafSubjectCommonName: nil,
                leafSHA256: nil,
                chainLength: 0,
                hardwareBindingVerified: false,
                errorMessage: "No valid X.509 certificates found in attestation chain"
            )
        }

        let leafDER = SecCertificateCopyData(leaf) as Data
        let leafSHA256 = SHA256.hash(data: leafDER).map { String(format: "%02x", $0) }.joined()
        let subjectSummary = SecCertificateCopySubjectSummary(leaf) as String?

        func fail(_ message: String, hwBound: Bool = false) -> ManagedDeviceAttestationResult {
            ManagedDeviceAttestationResult(
                isValid: false,
                leafSubjectCommonName: subjectSummary,
                leafSHA256: leafSHA256,
                chainLength: chain.count,
                hardwareBindingVerified: hwBound,
                errorMessage: message
            )
        }

        if strictProductionMode && pinnedRootsData == nil {
            return fail("Strict production MDM attestation requires pinned root CA anchors")
        }

        // Verify leaf public key meets minimum cryptographic strength.
        if let keyError = validateLeafPublicKeyStrength(leaf) {
            return fail(keyError)
        }

        let policy = SecPolicyCreateBasicX509()
        var trustRef: SecTrust?
        let createStatus = SecTrustCreateWithCertificates(chain as CFArray, policy, &trustRef)
        guard createStatus == errSecSuccess, let trust = trustRef else {
            return fail("SecTrustCreateWithCertificates failed (OSStatus \(createStatus))")
        }

        var pinnedAnchors: [SecCertificate] = []
        if let pinnedRootsData {
            let anchors = parseCertificates(from: pinnedRootsData)
            guard !anchors.isEmpty else {
                return fail("Pinned root certificate data contained no valid X.509 anchors")
            }
            pinnedAnchors = anchors
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }

        let evalDate = evaluationDate ?? Date()
        SecTrustSetVerifyDate(trust, evalDate as CFDate)

        var cfError: CFError?
        let trusted = SecTrustEvaluateWithError(trust, &cfError)
        guard trusted else {
            let msg = (cfError as Error?)?.localizedDescription ?? "Certificate chain failed X.509 trust evaluation"
            return fail(msg)
        }

        // Inspect the full evaluated certificate chain returned by Security.framework.
        let evaluatedChain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? chain
        guard !evaluatedChain.isEmpty else {
            return fail("Evaluated X.509 certificate chain is empty")
        }

        // In strict production mode, reject self-signed leaf certificates where the leaf itself
        // is the only certificate / anchor (must be issued by a distinct CA anchor).
        if strictProductionMode {
            let anchorDERs = Set(pinnedAnchors.map { SecCertificateCopyData($0) as Data })
            if evaluatedChain.count < 2 || anchorDERs.contains(leafDER) {
                return fail("Strict production mode rejects self-signed leaf certificates; must chain to a distinct CA root")
            }
        }

        // Explicitly verify validity period (notBefore <= evalDate <= notAfter) on every cert in the chain
        // and Basic Constraints (CA:TRUE) on every non-leaf issuer certificate.
        for (index, cert) in evaluatedChain.enumerated() {
            if let dateErr = validateValidityDates(cert, at: evalDate) {
                return fail("Certificate[\(index)] \(dateErr)")
            }
            if index > 0 {
                if !isCACertificate(cert) {
                    return fail("Non-leaf certificate[\(index)] lacks CA Basic Constraints")
                }
            }
        }

        // Verify optional hardware-attestation metadata binding (device serial / UDID / CN / SAN).
        let hardwareBound: Bool
        if let expected = expectedHardwareIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty {
            guard expected.count >= 4 else {
                return fail("Expected hardware identifier must be at least 4 characters")
            }
            hardwareBound = certificate(leaf, bindsHardwareIdentifier: expected, subjectSummary: subjectSummary)
            if !hardwareBound {
                return fail("Attestation leaf certificate does not bind expected hardware identifier")
            }
        } else {
            hardwareBound = true
        }

        return ManagedDeviceAttestationResult(
            isValid: true,
            leafSubjectCommonName: subjectSummary,
            leafSHA256: leafSHA256,
            chainLength: evaluatedChain.count,
            hardwareBindingVerified: hardwareBound,
            errorMessage: nil
        )
    }

    private static func validateLeafPublicKeyStrength(_ cert: SecCertificate) -> String? {
        guard let pubKey = SecCertificateCopyKey(cert),
              let attrs = SecKeyCopyAttributes(pubKey) as? [String: Any] else {
            return "Unable to extract public key from leaf certificate"
        }
        let keyType = attrs[kSecAttrKeyType as String] as? String
        let keyBits = attrs[kSecAttrKeySizeInBits as String] as? Int ?? 0
        if keyType == (kSecAttrKeyTypeRSA as String) {
            if keyBits < 2048 {
                return "Leaf RSA public key too weak (\(keyBits) bits; minimum 2048)"
            }
        } else if keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            if keyBits < 256 {
                return "Leaf EC public key too weak (\(keyBits) bits; minimum 256)"
            }
        } else if keyBits < 256 {
            return "Leaf public key strength insufficient (\(keyBits) bits)"
        }
        return nil
    }

    private static func validateValidityDates(_ cert: SecCertificate, at date: Date) -> String? {
        let keys: [CFString] = [kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter]
        guard let values = SecCertificateCopyValues(cert, keys as CFArray, nil) as? [String: Any] else {
            return "failed to parse X.509 validity dates"
        }
        let notBefore = extractDate(from: values[kSecOIDX509V1ValidityNotBefore as String])
        let notAfter = extractDate(from: values[kSecOIDX509V1ValidityNotAfter as String])
        guard let notBefore, let notAfter else {
            return "missing notBefore or notAfter validity timestamp"
        }
        if date < notBefore {
            return "is not yet valid (notBefore in the future)"
        }
        if date > notAfter {
            return "has expired (notAfter in the past)"
        }
        return nil
    }

    private static func extractDate(from entry: Any?) -> Date? {
        guard let dict = entry as? [String: Any], let raw = dict[kSecPropertyKeyValue as String] else {
            return nil
        }
        if let date = raw as? Date {
            return date
        }
        if let num = raw as? NSNumber {
            // Security.framework encodes X.509 validity dates as CFAbsoluteTime (seconds since 2001-01-01).
            return Date(timeIntervalSinceReferenceDate: num.doubleValue)
        }
        return nil
    }

    private static func isCACertificate(_ cert: SecCertificate) -> Bool {
        let keys: [CFString] = [kSecOIDBasicConstraints]
        guard let values = SecCertificateCopyValues(cert, keys as CFArray, nil) as? [String: Any],
              let bcDict = values[kSecOIDBasicConstraints as String] as? [String: Any],
              let items = bcDict[kSecPropertyKeyValue as String] as? [[String: Any]] else {
            return false
        }
        for item in items {
            let label = (item[kSecPropertyKeyLabel as String] as? String)?.lowercased() ?? ""
            if label.contains("certificate authority") || label == "ca" {
                if let strVal = item[kSecPropertyKeyValue as String] as? String {
                    let v = strVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return v == "yes" || v == "true" || v == "1"
                }
                if let boolVal = item[kSecPropertyKeyValue as String] as? Bool {
                    return boolVal
                }
                if let numVal = item[kSecPropertyKeyValue as String] as? NSNumber {
                    return numVal.boolValue
                }
            }
        }
        return false
    }

    /// Checks hardware identifier binding against structured X.509 Subject / SAN / Apple Attestation
    /// fields rather than matching arbitrary bytes in the raw certificate signature.
    private static func certificate(
        _ cert: SecCertificate,
        bindsHardwareIdentifier expected: String,
        subjectSummary: String?
    ) -> Bool {
        if let subjectSummary, subjectSummary.localizedCaseInsensitiveContains(expected) {
            return true
        }
        let keys: [CFString] = [kSecOIDX509V1SubjectName, kSecOIDSubjectAltName]
        guard let values = SecCertificateCopyValues(cert, keys as CFArray, nil) as? [String: Any] else {
            return false
        }
        return containsStructuredString(values, matching: expected)
    }

    private static func containsStructuredString(_ value: Any, matching needle: String) -> Bool {
        if let s = value as? String {
            return s.localizedCaseInsensitiveContains(needle)
        }
        if let d = value as? Data, let s = String(data: d, encoding: .utf8) {
            return s.localizedCaseInsensitiveContains(needle)
        }
        if let arr = value as? [Any] {
            return arr.contains { containsStructuredString($0, matching: needle) }
        }
        if let dict = value as? [String: Any] {
            return dict.values.contains { containsStructuredString($0, matching: needle) }
        }
        return false
    }
}

/// Complete, cryptographically attestable host security posture snapshot.
struct HostSecurityPosture: Codable, Sendable, Equatable {
    var collectedAt: Date
    var sip: SIPStatus
    var ssv: SSVStatus
    var bootSecurity: BootSecurityPolicy
    var bootSecuritySource: String
    var codeSignature: CodeSignaturePosture
    var debuggerAttached: Bool
    var denyAttachResult: DenyAttachResult
    var mdm: MDMPosture
    var secureEnclaveAvailable: Bool
    var secureEnclaveKeyBacked: Bool
    var vmLockdownCompliant: Bool
    /// True only when `VZFileHandleNetworkDeviceAttachment` userspace isolation is enforced
    /// and host `vmnet` NAT (`VZNATNetworkDeviceAttachment`) is disabled.
    var userspaceNetworkIsolated: Bool
    /// True only when a fail-closed Ditto Egress Relay is configured and enforced (`ditto_relay`).
    var egressRelayEnforced: Bool
    /// Active wire-level egress routing policy (`ditto_relay` default; `direct_residential` rejected today).
    var egressPolicy: EgressPolicy
    /// True only when the worker runs as a non-root account separate from the interactive user or sandbox-confined.
    var unprivilegedWorkerUser: Bool
    /// True only when the worker process is actively confined inside a macOS Seatbelt sandbox.
    var seatbeltSandboxActive: Bool
    /// Highest security tier this host satisfies without dev overrides.
    var highestEligibleTier: SecurityTier
    var tier2Eligible: Bool
    var tier2StrictMDMEligible: Bool
    /// True when all 4 self-hostable isolation gates + `ditto_relay` egress policy are active for `public_pool`.
    var publicPoolIsolationReady: Bool
    /// Explicit human- and machine-readable reasons blocking Tier 2 (or requested tier) eligibility.
    var blockingReasons: [String]
    /// Explicit reasons blocking Tier 2 Strict MDM eligibility.
    var strictMDMBlockingReasons: [String]
    /// Explicit reasons blocking `public_pool` self-hostable isolation readiness.
    var publicPoolBlockingReasons: [String]

    init(
        collectedAt: Date,
        sip: SIPStatus,
        ssv: SSVStatus,
        bootSecurity: BootSecurityPolicy,
        bootSecuritySource: String,
        codeSignature: CodeSignaturePosture,
        debuggerAttached: Bool,
        denyAttachResult: DenyAttachResult,
        mdm: MDMPosture,
        secureEnclaveAvailable: Bool,
        secureEnclaveKeyBacked: Bool,
        vmLockdownCompliant: Bool,
        userspaceNetworkIsolated: Bool = false,
        egressRelayEnforced: Bool = false,
        egressPolicy: EgressPolicy = .dittoRelay,
        unprivilegedWorkerUser: Bool = false,
        seatbeltSandboxActive: Bool = false,
        highestEligibleTier: SecurityTier,
        tier2Eligible: Bool,
        tier2StrictMDMEligible: Bool,
        publicPoolIsolationReady: Bool = false,
        blockingReasons: [String],
        strictMDMBlockingReasons: [String],
        publicPoolBlockingReasons: [String] = []
    ) {
        self.collectedAt = collectedAt
        self.sip = sip
        self.ssv = ssv
        self.bootSecurity = bootSecurity
        self.bootSecuritySource = bootSecuritySource
        self.codeSignature = codeSignature
        self.debuggerAttached = debuggerAttached
        self.denyAttachResult = denyAttachResult
        self.mdm = mdm
        self.secureEnclaveAvailable = secureEnclaveAvailable
        self.secureEnclaveKeyBacked = secureEnclaveKeyBacked
        self.vmLockdownCompliant = vmLockdownCompliant
        self.userspaceNetworkIsolated = userspaceNetworkIsolated
        self.egressRelayEnforced = egressRelayEnforced
        self.egressPolicy = egressPolicy
        self.unprivilegedWorkerUser = unprivilegedWorkerUser
        self.seatbeltSandboxActive = seatbeltSandboxActive
        self.highestEligibleTier = highestEligibleTier
        self.tier2Eligible = tier2Eligible
        self.tier2StrictMDMEligible = tier2StrictMDMEligible
        self.publicPoolIsolationReady = publicPoolIsolationReady
        self.blockingReasons = blockingReasons
        self.strictMDMBlockingReasons = strictMDMBlockingReasons
        self.publicPoolBlockingReasons = publicPoolBlockingReasons
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        collectedAt = try c.decode(Date.self, forKey: .collectedAt)
        sip = try c.decode(SIPStatus.self, forKey: .sip)
        ssv = try c.decode(SSVStatus.self, forKey: .ssv)
        bootSecurity = try c.decode(BootSecurityPolicy.self, forKey: .bootSecurity)
        bootSecuritySource = try c.decode(String.self, forKey: .bootSecuritySource)
        codeSignature = try c.decode(CodeSignaturePosture.self, forKey: .codeSignature)
        debuggerAttached = try c.decode(Bool.self, forKey: .debuggerAttached)
        denyAttachResult = try c.decode(DenyAttachResult.self, forKey: .denyAttachResult)
        mdm = try c.decode(MDMPosture.self, forKey: .mdm)
        secureEnclaveAvailable = try c.decode(Bool.self, forKey: .secureEnclaveAvailable)
        secureEnclaveKeyBacked = try c.decode(Bool.self, forKey: .secureEnclaveKeyBacked)
        vmLockdownCompliant = try c.decode(Bool.self, forKey: .vmLockdownCompliant)
        userspaceNetworkIsolated = try c.decodeIfPresent(Bool.self, forKey: .userspaceNetworkIsolated) ?? false
        egressRelayEnforced = try c.decodeIfPresent(Bool.self, forKey: .egressRelayEnforced) ?? false
        egressPolicy = try c.decodeIfPresent(EgressPolicy.self, forKey: .egressPolicy) ?? .dittoRelay
        unprivilegedWorkerUser = try c.decodeIfPresent(Bool.self, forKey: .unprivilegedWorkerUser) ?? false
        seatbeltSandboxActive = try c.decodeIfPresent(Bool.self, forKey: .seatbeltSandboxActive) ?? false
        highestEligibleTier = try c.decode(SecurityTier.self, forKey: .highestEligibleTier)
        tier2Eligible = try c.decode(Bool.self, forKey: .tier2Eligible)
        tier2StrictMDMEligible = try c.decode(Bool.self, forKey: .tier2StrictMDMEligible)
        publicPoolIsolationReady = try c.decodeIfPresent(Bool.self, forKey: .publicPoolIsolationReady) ?? false
        blockingReasons = try c.decode([String].self, forKey: .blockingReasons)
        strictMDMBlockingReasons = try c.decode([String].self, forKey: .strictMDMBlockingReasons)
        publicPoolBlockingReasons = try c.decodeIfPresent([String].self, forKey: .publicPoolBlockingReasons) ?? []
    }

    /// Evaluates self-hostable `public_pool` isolation blocking reasons deterministically.
    static func computePublicPoolBlockingReasons(
        userspaceNetworkIsolated: Bool,
        egressRelayEnforced: Bool,
        egressPolicy: EgressPolicy,
        unprivilegedWorkerUser: Bool,
        seatbeltSandboxActive: Bool
    ) -> [String] {
        var reasons: [String] = []
        if !userspaceNetworkIsolated {
            reasons.append("userspace-network-isolation-not-enforced")
        }
        if !egressRelayEnforced {
            reasons.append("egress-relay-not-enforced")
        }
        if !egressPolicy.isCurrentlyAuthorized || egressPolicy != .dittoRelay {
            reasons.append("egress-policy-not-authorized-for-public-pool:\(egressPolicy.rawValue)")
        }
        if !unprivilegedWorkerUser {
            reasons.append("unprivileged-worker-user-not-enforced")
        }
        if !seatbeltSandboxActive {
            reasons.append("seatbelt-sandbox-not-active")
        }
        return reasons
    }

    /// Evaluates whether this host posture satisfies `targetTier` (with optional pinned Team ID).
    func blockingReasons(
        for targetTier: SecurityTier,
        expectedTeamID: String? = nil
    ) -> [String] {
        Self.computeBlockingReasons(
            sip: sip,
            ssv: ssv,
            bootSecurity: bootSecurity,
            codeSignature: codeSignature,
            debuggerAttached: debuggerAttached,
            mdm: mdm,
            secureEnclaveKeyBacked: secureEnclaveKeyBacked,
            vmLockdownCompliant: vmLockdownCompliant,
            targetTier: targetTier,
            expectedTeamID: expectedTeamID
        )
    }

    func satisfies(_ targetTier: SecurityTier, expectedTeamID: String? = nil) -> Bool {
        blockingReasons(for: targetTier, expectedTeamID: expectedTeamID).isEmpty
    }

    /// Deterministic fail-closed evaluator for all `SecurityTier` policy gates.
    static func computeBlockingReasons(
        sip: SIPStatus,
        ssv: SSVStatus,
        bootSecurity: BootSecurityPolicy,
        codeSignature: CodeSignaturePosture,
        debuggerAttached: Bool,
        mdm: MDMPosture,
        secureEnclaveKeyBacked: Bool,
        vmLockdownCompliant: Bool,
        targetTier: SecurityTier,
        expectedTeamID: String? = nil
    ) -> [String] {
        if targetTier == .tier1Standard {
            return []
        }

        var reasons: [String] = []

        // 1. SIP strictly enabled (config == 0, no relaxed flags)
        if !sip.isStrictlyEnabled {
            if !sip.relaxedFlags.isEmpty {
                reasons.append("sip-relaxed-flags:\(sip.relaxedFlags.joined(separator: ","))")
            } else {
                reasons.append("sip-disabled-or-unverified")
            }
        }

        // 2. Signed / Sealed System Volume (SSV)
        if !ssv.authenticatedRootEnabled {
            reasons.append("ssv-authenticated-root-disabled")
        }
        if !ssv.rootMountedFromSealedSnapshot {
            reasons.append("ssv-root-not-sealed-snapshot")
        }

        // 3. Apple Silicon Boot Security Policy: never Reduced/Permissive; strict MDM also needs proof of Full
        if bootSecurity.isExplicitlyDowngraded {
            reasons.append("boot-security-downgraded:\(bootSecurity.rawValue)")
        } else if targetTier == .tier2StrictMDM && bootSecurity != .fullSecurity {
            reasons.append("boot-security-not-verified-full:\(bootSecurity.rawValue)")
        }

        // 4. Valid code signature + Hardened Runtime + no get-task-allow + non-ad-hoc + Apple signing authority + no DYLD bypasses
        if !codeSignature.isValid {
            reasons.append("code-signature-invalid")
        }
        if !codeSignature.isHardenedRuntime {
            reasons.append("hardened-runtime-not-enabled")
        }
        if codeSignature.hasGetTaskAllow {
            reasons.append("get-task-allow-entitlement-present")
        }
        if codeSignature.isAdHocSigned {
            reasons.append("code-signature-ad-hoc-not-allowed")
        }
        if !codeSignature.signingAuthorityValid {
            reasons.append("code-signature-authority-untrusted")
        }
        if codeSignature.hasDangerousDYLDEntitlements {
            reasons.append("dangerous-dyld-entitlement-present")
        }
        if codeSignature.dyldEnvironmentInjected {
            reasons.append("dyld-environment-injection-detected")
        }

        // 5. Anti-tamper: no debugger attached (P_TRACED)
        if debuggerAttached {
            reasons.append("debugger-attached-p-traced")
        }

        // 6. Secure Enclave key backing
        if !secureEnclaveKeyBacked {
            reasons.append("attestation-key-not-secure-enclave-backed")
        }

        // 7. Tier 2 VM lockdown compliance
        if !vmLockdownCompliant {
            reasons.append("vm-tier2-lockdown-not-enforced")
        }

        // Optional Team ID pinning (required in tier2StrictMDM, optional in tier2Confidential if configured)
        if let expectedTeamID, !expectedTeamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if codeSignature.teamIdentifier != expectedTeamID {
                reasons.append("team-id-mismatch:expected=\(expectedTeamID),actual=\(codeSignature.teamIdentifier ?? "none")")
            }
        }

        // 8. Tier 2 Strict MDM gates
        if targetTier == .tier2StrictMDM {
            if !mdm.isEnrolled {
                reasons.append("mdm-not-enrolled")
            }
            if !mdm.isADESupervised {
                reasons.append("mdm-not-ade-supervised")
            }
            if !mdm.attestationCertificateChainValid {
                reasons.append("managed-device-attestation-cert-invalid")
            }
            if codeSignature.teamIdentifier == nil || codeSignature.isAdHocSigned {
                reasons.append("developer-id-team-id-missing")
            }
        }

        return reasons
    }

    /// Constructs a `HostSecurityPosture` and computes its tier eligibility deterministically.
    static func build(
        collectedAt: Date = Date(),
        sip: SIPStatus,
        ssv: SSVStatus,
        bootSecurity: BootSecurityPolicy,
        bootSecuritySource: String,
        codeSignature: CodeSignaturePosture,
        debuggerAttached: Bool,
        denyAttachResult: DenyAttachResult,
        mdm: MDMPosture,
        secureEnclaveAvailable: Bool,
        secureEnclaveKeyBacked: Bool,
        vmLockdownCompliant: Bool = true,
        userspaceNetworkIsolated: Bool = false,
        egressRelayEnforced: Bool = false,
        egressPolicy: EgressPolicy = .dittoRelay,
        unprivilegedWorkerUser: Bool = false,
        seatbeltSandboxActive: Bool = false,
        expectedTeamID: String? = nil
    ) -> HostSecurityPosture {
        let tier2Reasons = computeBlockingReasons(
            sip: sip,
            ssv: ssv,
            bootSecurity: bootSecurity,
            codeSignature: codeSignature,
            debuggerAttached: debuggerAttached,
            mdm: mdm,
            secureEnclaveKeyBacked: secureEnclaveKeyBacked,
            vmLockdownCompliant: vmLockdownCompliant,
            targetTier: .tier2Confidential,
            expectedTeamID: expectedTeamID
        )
        let strictReasons = computeBlockingReasons(
            sip: sip,
            ssv: ssv,
            bootSecurity: bootSecurity,
            codeSignature: codeSignature,
            debuggerAttached: debuggerAttached,
            mdm: mdm,
            secureEnclaveKeyBacked: secureEnclaveKeyBacked,
            vmLockdownCompliant: vmLockdownCompliant,
            targetTier: .tier2StrictMDM,
            expectedTeamID: expectedTeamID
        )
        let publicPoolReasons = computePublicPoolBlockingReasons(
            userspaceNetworkIsolated: userspaceNetworkIsolated,
            egressRelayEnforced: egressRelayEnforced,
            egressPolicy: egressPolicy,
            unprivilegedWorkerUser: unprivilegedWorkerUser,
            seatbeltSandboxActive: seatbeltSandboxActive
        )

        let tier2OK = tier2Reasons.isEmpty
        let strictOK = strictReasons.isEmpty
        let highest: SecurityTier = strictOK ? .tier2StrictMDM : (tier2OK ? .tier2Confidential : .tier1Standard)

        return HostSecurityPosture(
            collectedAt: collectedAt,
            sip: sip,
            ssv: ssv,
            bootSecurity: bootSecurity,
            bootSecuritySource: bootSecuritySource,
            codeSignature: codeSignature,
            debuggerAttached: debuggerAttached,
            denyAttachResult: denyAttachResult,
            mdm: mdm,
            secureEnclaveAvailable: secureEnclaveAvailable,
            secureEnclaveKeyBacked: secureEnclaveKeyBacked,
            vmLockdownCompliant: vmLockdownCompliant,
            userspaceNetworkIsolated: userspaceNetworkIsolated,
            egressRelayEnforced: egressRelayEnforced,
            egressPolicy: egressPolicy,
            unprivilegedWorkerUser: unprivilegedWorkerUser,
            seatbeltSandboxActive: seatbeltSandboxActive,
            highestEligibleTier: highest,
            tier2Eligible: tier2OK,
            tier2StrictMDMEligible: strictOK,
            publicPoolIsolationReady: publicPoolReasons.isEmpty,
            blockingReasons: tier2Reasons,
            strictMDMBlockingReasons: strictReasons,
            publicPoolBlockingReasons: publicPoolReasons
        )
    }
}

/// Inspects live Apple Silicon & macOS host integrity primitives without security theater.
enum HostSecurityVerifier {
    private typealias CSRGetActiveConfigFn = @convention(c) (UnsafeMutablePointer<UInt32>) -> Int32

    /// Runs a full live host security check on the current Mac.
    static func collectPosture(
        attestationService: HardwareAttestationService? = nil,
        antiTamper: any AntiTamperChecking = AntiTamperGuard(),
        enforceDenyAttach: Bool = false,
        vmLockdownCompliant: Bool = true,
        networkPolicy: VMNetworkPolicy? = nil,
        expectedTeamID: String? = nil,
        mdmAttestationCertPath: String? = nil,
        mdmPinnedRootCertPath: String? = nil,
        expectedHardwareIdentifier: String? = nil
    ) -> HostSecurityPosture {
        let denyResult: DenyAttachResult = enforceDenyAttach
            ? antiTamper.enableDenyAttach(forceInTests: false)
            : .notRequired

        let sip = checkSIP()
        let ssv = checkSSV()
        let (bootPolicy, bootSource) = checkBootSecurityPolicy()
        let codeSig = checkCodeSignatureSelf(expectedTeamID: expectedTeamID)
        let debuggerAttached = antiTamper.isDebuggerAttached()
        let mdm = checkMDMPosture(
            attestationCertPath: mdmAttestationCertPath,
            pinnedRootCertPath: mdmPinnedRootCertPath,
            expectedHardwareIdentifier: expectedHardwareIdentifier,
            strictProductionMode: mdmPinnedRootCertPath != nil
        )
        let seAvailable = SecureEnclave.isAvailable
        let seKeyBacked: Bool
        if let attestationService, let backing = try? attestationService.keyBacking {
            seKeyBacked = (backing == .secureEnclave)
        } else {
            seKeyBacked = false
        }

        // Resolve effective VM network isolation policy (never claims userspace isolation unless enforced).
        let effectiveNetPolicy: VMNetworkPolicy
        if let explicit = networkPolicy {
            effectiveNetPolicy = explicit
        } else if let savedCompute = try? ConfigService().loadConfig().settings.compute,
                  let savedPolicy = try? savedCompute.effectiveNetworkPolicy() {
            effectiveNetPolicy = savedPolicy
        } else {
            effectiveNetPolicy = .egressTunnelDefault
        }

        let userspaceNetIsolated = (effectiveNetPolicy.attachmentKind == .userspaceFileHandle)
        let relayEnforced = userspaceNetIsolated &&
            effectiveNetPolicy.mode == .egressTunnel &&
            effectiveNetPolicy.egressPolicy == .dittoRelay &&
            (effectiveNetPolicy.egressTunnel?.endpoint?.isEmpty == false)
        let seatbeltActive = WorkerSandbox.isCurrentProcessSandboxed()
        let unprivilegedUser = WorkerSandbox.isUnprivilegedWorkerUser(seatbeltActive: seatbeltActive)

        return HostSecurityPosture.build(
            collectedAt: Date(),
            sip: sip,
            ssv: ssv,
            bootSecurity: bootPolicy,
            bootSecuritySource: bootSource,
            codeSignature: codeSig,
            debuggerAttached: debuggerAttached,
            denyAttachResult: denyResult,
            mdm: mdm,
            secureEnclaveAvailable: seAvailable,
            secureEnclaveKeyBacked: seKeyBacked,
            vmLockdownCompliant: vmLockdownCompliant && effectiveNetPolicy.attachmentKind != .hostNAT,
            userspaceNetworkIsolated: userspaceNetIsolated,
            egressRelayEnforced: relayEnforced,
            egressPolicy: effectiveNetPolicy.egressPolicy,
            unprivilegedWorkerUser: unprivilegedUser,
            seatbeltSandboxActive: seatbeltActive,
            expectedTeamID: expectedTeamID
        )
    }

    private static func readKernelCSRConfig() -> UInt32? {
        if let handle = dlopen(nil, RTLD_NOW),
           let sym = dlsym(handle, "csr_get_active_config") {
            let fn = unsafeBitCast(sym, to: CSRGetActiveConfigFn.self)
            var config: UInt32 = 0
            if fn(&config) == 0 {
                return config
            }
        }
        return nil
    }

    // MARK: - 1. Direct Kernel SIP Check

    static func checkSIP() -> SIPStatus {
        let kernelConfig = readKernelCSRConfig()

        let csrutil = runTool("/usr/bin/csrutil", arguments: ["status"])
        let csrutilOut = csrutil.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let csrutilSaysEnabled = csrutil.exitCode == 0 &&
            csrutilOut.localizedCaseInsensitiveContains("enabled") &&
            !csrutilOut.localizedCaseInsensitiveContains("disabled") &&
            !csrutilOut.localizedCaseInsensitiveContains("custom")

        let relaxed = kernelConfig.map { SIPStatus.decodeRelaxedFlags($0) } ?? []

        let source: String
        let enabled: Bool
        switch (kernelConfig, csrutil.exitCode == 0) {
        case (let cfg?, true):
            source = "csr_get_active_config+csrutil"
            enabled = (cfg == 0) && csrutilSaysEnabled
        case (let cfg?, false):
            source = "csr_get_active_config"
            enabled = (cfg == 0)
        case (nil, true):
            source = "csrutil"
            enabled = csrutilSaysEnabled
        case (nil, false):
            source = "unavailable"
            enabled = false
        }

        return SIPStatus(
            isEnabled: enabled,
            rawConfig: kernelConfig,
            relaxedFlags: relaxed,
            csrutilOutput: csrutilOut.isEmpty ? nil : csrutilOut,
            source: source
        )
    }

    // MARK: - 2. Signed / Sealed System Volume (SSV) Check

    static func checkSSV() -> SSVStatus {
        let res = runTool("/usr/bin/csrutil", arguments: ["authenticated-root", "status"])
        let out = res.output.trimmingCharacters(in: .whitespacesAndNewlines)

        // Direct XNU kernel volume-seal capability query (works inside strict Seatbelt sandboxes
        // where DiskArbitration / storagekitd / `/sbin/mount` are intentionally denied).
        struct VolCapBuf {
            var length: UInt32 = 0
            var capabilities: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
            var valid: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        }
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_CAPABILITIES)
        var volCapBuf = VolCapBuf()
        let kernelVolumeSealed = getattrlist("/", &attrs, &volCapBuf, MemoryLayout<VolCapBuf>.size, 0) == 0 &&
            volCapBuf.length >= UInt32(MemoryLayout<VolCapBuf>.size) &&
            (volCapBuf.valid.0 & UInt32(VOL_CAP_FMT_SEALED)) != 0 &&
            (volCapBuf.capabilities.0 & UInt32(VOL_CAP_FMT_SEALED)) != 0

        // Direct XNU `statfs("/")` check for read-only APFS snapshot root.
        var rootSource: String?
        var isReadOnlyAPFS = false
        var isReadOnlyAPFSSnapshot = false
        var fs = statfs()
        if statfs("/", &fs) == 0 {
            let fsType = withUnsafePointer(to: &fs.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            let mntFrom = withUnsafePointer(to: &fs.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            rootSource = mntFrom
            let flags = UInt32(bitPattern: Int32(fs.f_flags))
            let isReadOnly = (flags & UInt32(MNT_RDONLY)) != 0
            let isSnapshot = (flags & UInt32(MNT_SNAPSHOT)) != 0
            isReadOnlyAPFS = (fsType.lowercased() == "apfs") && isReadOnly
            isReadOnlyAPFSSnapshot = isReadOnlyAPFS && isSnapshot
        }

        let mountRes = runTool("/sbin/mount", arguments: [])
        let rootMountLine = mountRes.exitCode == 0
            ? mountRes.output
                .split(separator: "\n")
                .first { $0.contains(" on / (") }
                .map(String.init)
            : nil

        let sealedFlagInMount = rootMountLine?.localizedCaseInsensitiveContains("sealed") == true
        let readOnlyAPFSInMount = rootMountLine.map {
            $0.localizedCaseInsensitiveContains("apfs") && $0.localizedCaseInsensitiveContains("read-only")
        } ?? false

        return evaluateSSV(
            csrutilExitCode: res.exitCode,
            csrutilOutput: out,
            kernelCSRConfig: readKernelCSRConfig(),
            kernelVolumeSealed: kernelVolumeSealed,
            isReadOnlyAPFS: isReadOnlyAPFS,
            isReadOnlyAPFSSnapshot: isReadOnlyAPFSSnapshot,
            sealedFlagInMount: sealedFlagInMount,
            readOnlyAPFSInMount: readOnlyAPFSInMount,
            rootSource: rootSource
        )
    }

    /// Pure fail-closed SSV combiner combining `csrutil` cross-check with kernel-native
    /// `getattrlist(VOL_CAP_FMT_SEALED)`, `statfs(MNT_RDONLY|MNT_SNAPSHOT)`, and `csr_get_active_config`.
    static func evaluateSSV(
        csrutilExitCode: Int32,
        csrutilOutput: String,
        kernelCSRConfig: UInt32?,
        kernelVolumeSealed: Bool,
        isReadOnlyAPFS: Bool,
        isReadOnlyAPFSSnapshot: Bool,
        sealedFlagInMount: Bool,
        readOnlyAPFSInMount: Bool,
        rootSource: String?
    ) -> SSVStatus {
        let csrAllowUnauthenticatedRoot: UInt32 = 0x0800
        let csrutilSaysDisabled = csrutilExitCode == 0 &&
            csrutilOutput.localizedCaseInsensitiveContains("disabled")
        let csrutilSaysEnabled = csrutilExitCode == 0 &&
            csrutilOutput.localizedCaseInsensitiveContains("enabled") &&
            !csrutilSaysDisabled
        let kernelCSRAllowsUnauthRoot = kernelCSRConfig.map { ($0 & csrAllowUnauthenticatedRoot) != 0 } ?? false
        let kernelAuthRootVerified = kernelCSRConfig != nil &&
            !kernelCSRAllowsUnauthRoot &&
            kernelVolumeSealed &&
            isReadOnlyAPFSSnapshot

        // Fail closed if either csrutil explicitly reports disabled or kernel CSR has
        // CSR_ALLOW_UNAUTHENTICATED_ROOT (0x0800) set.
        let authRootEnabled: Bool
        if csrutilSaysDisabled || kernelCSRAllowsUnauthRoot {
            authRootEnabled = false
        } else {
            authRootEnabled = csrutilSaysEnabled || kernelAuthRootVerified
        }

        // On macOS 11+ Apple Silicon, `/` is mounted with `(apfs, sealed, local, read-only, ...)`
        // from a snapshot device (e.g. `/dev/disk3s1s1`).
        let rootSealed: Bool
        if csrutilSaysDisabled || kernelCSRAllowsUnauthRoot {
            rootSealed = false
        } else {
            rootSealed = sealedFlagInMount ||
                (kernelVolumeSealed && isReadOnlyAPFSSnapshot) ||
                (authRootEnabled && isReadOnlyAPFS && readOnlyAPFSInMount)
        }

        let statusOutput: String?
        if csrutilExitCode == 0 && !csrutilOutput.isEmpty {
            statusOutput = csrutilOutput
        } else if kernelAuthRootVerified, let cfg = kernelCSRConfig {
            statusOutput = "kernel-verified(VOL_CAP_FMT_SEALED+MNT_SNAPSHOT+csr=0x\(String(cfg, radix: 16)))"
        } else {
            statusOutput = csrutilOutput.isEmpty ? nil : csrutilOutput
        }

        return SSVStatus(
            authenticatedRootEnabled: authRootEnabled,
            rootMountedFromSealedSnapshot: rootSealed,
            rootMountSource: rootSource,
            statusOutput: statusOutput
        )
    }

    // MARK: - 3. Apple Silicon Boot Security Policy Check

    static func checkBootSecurityPolicy() -> (BootSecurityPolicy, String) {
        // The chip-level properties can prove a downgrade but never Full Security.
        if let downgrade = readIOKitBootSecurityDowngrade() {
            return downgrade
        }
        // The booted LocalPolicy, readable without root on Apple Silicon.
        if let localPolicy = readLocalPolicy() {
            return (localPolicy, "IODeviceTree:/chosen/asmb")
        }
        let bputil = runTool("/usr/bin/bputil", arguments: ["-d"])
        if bputil.exitCode == 0 {
            let policy = parseBputilOutput(bputil.output)
            if policy != .unreadable { return (policy, "bputil") }
        }
        return (.unreadable, "unreadable")
    }

    /// Classifies the `lp-*` flags iBoot publishes from the booted LocalPolicy.
    /// `smb0` marks Reduced Security, `smb0` with `smb1` marks Permissive Security, and `smb2` allows
    /// third-party kernel extensions. Under Full Security all three are absent. `smb1` without `smb0`
    /// is not a documented state, so it is reported as the weaker of the two policies.
    /// Returns `nil` unless `lp-lpnh`, the policy's nonce hash, shows a LocalPolicy was published.
    static func evaluateLocalPolicy(_ properties: [String: Data]) -> BootSecurityPolicy? {
        guard properties["lp-lpnh"]?.isEmpty == false else { return nil }
        func isSet(_ key: String) -> Bool { properties[key]?.contains { $0 != 0 } ?? false }
        if isSet("lp-smb1") { return .permissiveSecurity }
        if isSet("lp-smb0") || isSet("lp-smb2") { return .reducedSecurity }
        return .fullSecurity
    }

    private static func readLocalPolicy() -> BootSecurityPolicy? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen/asmb")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = unmanaged?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return evaluateLocalPolicy(properties.compactMapValues { value in
            if let data = value as? Data { return data }
            if let number = value as? NSNumber { return Data([number.uint64Value == 0 ? 0 : 1]) }
            return nil
        })
    }

    /// Parses `bputil -d`, for example `Security Mode:               Full       (smb0): absent`.
    /// Full Security also needs the line saying third-party kernel extensions are disabled.
    static func parseBputilOutput(_ output: String) -> BootSecurityPolicy {
        var mode = BootSecurityPolicy.unreadable
        var allowsThirdPartyKexts: Bool?
        for line in output.lowercased().split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let value = parts[1].split(separator: " ").first else { continue }
            switch (parts[0].trimmingCharacters(in: .whitespaces), value) {
            case ("security mode", "full"): mode = .fullSecurity
            case ("security mode", "reduced"): mode = .reducedSecurity
            case ("security mode", "permissive"): mode = .permissiveSecurity
            case ("3rd party kexts status", "enabled"): allowsThirdPartyKexts = true
            case ("3rd party kexts status", "disabled"): allowsThirdPartyKexts = false
            default: continue
            }
        }
        guard mode == .fullSecurity else { return mode }
        switch allowsThirdPartyKexts {
        case false?: return .fullSecurity
        case true?: return .reducedSecurity
        case nil: return .unreadable
        }
    }

    private static func readIOKitBootSecurityDowngrade() -> (BootSecurityPolicy, String)? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }

        func readUInt32Property(_ key: String) -> UInt32? {
            guard let ref = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
                return nil
            }
            if let num = ref as? NSNumber {
                return num.uint32Value
            }
            if let data = ref as? Data {
                if data.count >= 4 {
                    return data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                } else if data.count == 1 {
                    return UInt32(data[0])
                }
            }
            return nil
        }

        func readUInt64Property(_ key: String) -> UInt64? {
            guard let ref = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
                return nil
            }
            if let data = ref as? Data, data.count >= 8 {
                return data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            }
            if let num = ref as? NSNumber {
                return num.uint64Value
            }
            return nil
        }

        let effectiveAP = readUInt32Property("effective-security-mode-ap")
            ?? readUInt32Property("effective-security-mode")
        let effectiveSEP = readUInt32Property("effective-security-mode-sep")
        let certMode = readUInt32Property("certificate-security-mode")
        let bootSec = readUInt32Property("boot-security")

        if let bootSec {
            switch bootSec {
            case 1: return (.reducedSecurity, "IODeviceTree:/chosen(boot-security)")
            case 0: return (.permissiveSecurity, "IODeviceTree:/chosen(boot-security)")
            default: break
            }
        }

        if let ap = effectiveAP {
            if ap == 0 || effectiveSEP == 0 {
                return (.permissiveSecurity, "IODeviceTree:/chosen(effective-security-mode)")
            }
            // Check if any restore/LocalPolicy security overrides are non-zero.
            let overrides = [
                readUInt64Property("restore-security-overrides0") ?? 0,
                readUInt64Property("restore-security-overrides1") ?? 0,
                readUInt64Property("restore-security-overrides2") ?? 0,
                readUInt64Property("restore-security-overrides3") ?? 0
            ]
            let hasOverrides = overrides.contains { $0 != 0 }
            if hasOverrides || certMode == 0 {
                return (.reducedSecurity, "IODeviceTree:/chosen(effective-security-mode-ap+overrides)")
            }
        }

        return nil
    }

    // MARK: - 4. Hardened Runtime & Code Signature Self-Check

    private static let dangerousDYLDEntitlementKeys: [String] = [
        "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-unsigned-executable-memory",
        "com.apple.security.cs.debugger"
    ]

    /// Detects whether any `DYLD_*` dynamic-linker injection variables exist in `environment`.
    static func hasInjectedDYLDEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment.keys.contains { key in
            let upper = key.uppercased()
            return upper == "DYLD_INSERT_LIBRARIES" ||
                upper == "DYLD_FRAMEWORK_PATH" ||
                upper == "DYLD_LIBRARY_PATH" ||
                upper == "DYLD_FALLBACK_LIBRARY_PATH" ||
                upper == "DYLD_IMAGE_SUFFIX"
        }
    }

    static func checkCodeSignatureSelf(expectedTeamID: String? = nil) -> CodeSignaturePosture {
        let dyldInjected = hasInjectedDYLDEnvironment()

        var selfCode: SecCode?
        let copySelfStatus = SecCodeCopySelf(SecCSFlags(), &selfCode)
        guard copySelfStatus == errSecSuccess, let code = selfCode else {
            let fallbackPath = currentExecutablePath()
            return CodeSignaturePosture(
                isValid: false,
                isHardenedRuntime: false,
                hasGetTaskAllow: false,
                isAdHocSigned: false,
                teamIdentifier: nil,
                signingIdentifier: nil,
                binarySHA256: fallbackPath.flatMap { sha256OfFile(atPath: $0) },
                executablePath: fallbackPath,
                validationError: "SecCodeCopySelf failed (OSStatus \(copySelfStatus))",
                hasDangerousDYLDEntitlements: false,
                signingAuthorityValid: false,
                dyldEnvironmentInjected: dyldInjected
            )
        }

        var validityError: Unmanaged<CFError>?
        let strictFlags = SecCSFlags(rawValue: kSecCSStrictValidate)
        let validStatus = SecCodeCheckValidityWithErrors(code, strictFlags, nil, &validityError)
        let isValid = (validStatus == errSecSuccess)
        var errorMsg: String? = isValid
            ? nil
            : ((validityError?.takeRetainedValue() as Error?)?.localizedDescription ?? "SecCodeCheckValidityWithErrors failed (OSStatus \(validStatus))")

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)

        // Resolve the authoritative on-disk Mach-O path directly from Security.framework
        // (never trusting argv[0]). Note: for .app bundles, SecCodeCopyPath returns the bundle
        // directory, so only use it when it points to a regular Mach-O file; otherwise use
        // _NSGetExecutablePath + realpath to locate the actual Mach-O binary inside the bundle.
        var verifiedExecPath: String?
        if staticStatus == errSecSuccess, let sCode = staticCode {
            var pathURL: CFURL?
            if SecCodeCopyPath(sCode, SecCSFlags(), &pathURL) == errSecSuccess, let url = pathURL as URL? {
                var st = stat()
                if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                    verifiedExecPath = url.path
                }
            }
        }
        let execPath = verifiedExecPath ?? currentExecutablePath()
        let binaryDigest = execPath.flatMap { sha256OfFile(atPath: $0) }

        var infoDict: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation | kSecCSDynamicInformation)
        let infoStatus: OSStatus
        if staticStatus == errSecSuccess, let sCode = staticCode {
            infoStatus = SecCodeCopySigningInformation(sCode, infoFlags, &infoDict)
        } else {
            infoStatus = staticStatus
        }

        var isHardened = false
        var isAdHoc = false
        var hasGetTaskAllow = false
        var hasDangerousDYLD = false
        var hasCertificates = false
        var teamID: String?
        var signingID: String?

        if infoStatus == errSecSuccess, let dict = infoDict as? [String: Any] {
            let runtimeMask = SecCodeSignatureFlags.runtime.rawValue
            let adhocMask = SecCodeSignatureFlags.adhoc.rawValue
            if let flagsNum = dict[kSecCodeInfoFlags as String] as? UInt32 {
                isHardened = (flagsNum & runtimeMask) != 0
                isAdHoc = (flagsNum & adhocMask) != 0
            } else if let flagsNum = dict[kSecCodeInfoFlags as String] as? Int {
                let u = UInt32(bitPattern: Int32(truncatingIfNeeded: flagsNum))
                isHardened = (u & runtimeMask) != 0
                isAdHoc = (u & adhocMask) != 0
            }

            teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String
            signingID = dict[kSecCodeInfoIdentifier as String] as? String
            if let certs = dict[kSecCodeInfoCertificates as String] as? [Any], !certs.isEmpty {
                hasCertificates = true
            }

            if let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] {
                hasGetTaskAllow = isEntitlementTruthy(entitlements["com.apple.security.get-task-allow"])
                for key in dangerousDYLDEntitlementKeys {
                    if isEntitlementTruthy(entitlements[key]) {
                        hasDangerousDYLD = true
                        break
                    }
                }
            }
        }

        // Verify signing authority anchors to Apple (Developer ID / Apple signing chain)
        // and optionally binds the leaf subject OU to expectedTeamID.
        var authorityValid = false
        if isValid && !isAdHoc && hasCertificates, staticStatus == errSecSuccess, let sCode = staticCode {
            let reqString: String
            if let expectedTeamID,
               expectedTeamID.count == 10,
               expectedTeamID.utf8.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }) {
                reqString = "anchor apple generic and certificate leaf[subject.OU] = \"\(expectedTeamID)\""
            } else {
                reqString = "anchor apple generic"
            }
            var requirement: SecRequirement?
            if SecRequirementCreateWithString(reqString as CFString, SecCSFlags(), &requirement) == errSecSuccess,
               let req = requirement {
                var reqErr: Unmanaged<CFError>?
                let reqStatus = SecStaticCodeCheckValidityWithErrors(sCode, strictFlags, req, &reqErr)
                authorityValid = (reqStatus == errSecSuccess)
                if !authorityValid && errorMsg == nil {
                    errorMsg = (reqErr?.takeRetainedValue() as Error?)?.localizedDescription
                        ?? "Signing authority requirement failed (OSStatus \(reqStatus))"
                }
            }
        }

        return CodeSignaturePosture(
            isValid: isValid,
            isHardenedRuntime: isHardened,
            hasGetTaskAllow: hasGetTaskAllow,
            isAdHocSigned: isAdHoc,
            teamIdentifier: teamID,
            signingIdentifier: signingID,
            binarySHA256: binaryDigest,
            executablePath: execPath,
            validationError: errorMsg,
            hasDangerousDYLDEntitlements: hasDangerousDYLD,
            signingAuthorityValid: authorityValid,
            dyldEnvironmentInjected: dyldInjected
        )
    }

    private static func isEntitlementTruthy(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        return false
    }

    // MARK: - 5. Apple MDM Supervision & Managed Device Attestation

    static func checkMDMPosture(
        attestationCertPath: String? = nil,
        pinnedRootCertPath: String? = nil,
        expectedHardwareIdentifier: String? = nil,
        strictProductionMode: Bool = false
    ) -> MDMPosture {
        let profiles = runTool("/usr/bin/profiles", arguments: ["status", "-type", "enrollment"])
        let out = profiles.output.trimmingCharacters(in: .whitespacesAndNewlines)

        let parsed = parseProfilesEnrollmentOutput(out)

        // Check optional Managed Device Attestation X.509 cert chain on disk if configured
        var certValid = false
        var certCN: String?
        var certSHA: String?
        var certErr: String?

        if let certPath = attestationCertPath, !certPath.isEmpty {
            do {
                let certData = try readRegularFileSafely(atPath: certPath, maxBytes: 256 * 1024)
                let rootData = try pinnedRootCertPath.map { try readRegularFileSafely(atPath: $0, maxBytes: 256 * 1024) }
                let result = ManagedDeviceAttestationVerifier.verifyCertificateChain(
                    leafAndIntermediatesData: certData,
                    pinnedRootsData: rootData,
                    expectedHardwareIdentifier: expectedHardwareIdentifier,
                    strictProductionMode: strictProductionMode
                )
                certValid = result.isValid
                certCN = result.leafSubjectCommonName
                certSHA = result.leafSHA256
                certErr = result.errorMessage
            } catch {
                certErr = "Failed to load MDM attestation certificate: \(error.localizedDescription)"
            }
        }

        return MDMPosture(
            isEnrolled: parsed.isEnrolled,
            isADESupervised: parsed.isADESupervised,
            recoveryLockEnabled: nil, // Querying Recovery Lock status requires MDM/root bputil on Apple Silicon
            enrollmentOutput: out.isEmpty ? nil : out,
            attestationCertificateChainValid: certValid,
            attestationSubjectCommonName: certCN,
            attestationLeafSHA256: certSHA,
            attestationError: certErr
        )
    }

    static func parseProfilesEnrollmentOutput(_ output: String) -> (isEnrolled: Bool, isADESupervised: Bool) {
        var enrolled = false
        var ade = false
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if line.hasPrefix("enrolled via dep:") {
                ade = line.contains(": yes")
            } else if line.hasPrefix("mdm enrollment:") {
                enrolled = line.contains(": yes")
            }
        }
        return (enrolled, ade)
    }

    // MARK: - Helpers

    /// Resolves the kernel-reported executable path via `_NSGetExecutablePath` + `realpath`,
    /// never trusting attacker-controllable `argv[0]`.
    private static func currentExecutablePath() -> String? {
        var bufSize: UInt32 = UInt32(MAXPATHLEN)
        var rawBuf = [CChar](repeating: 0, count: Int(bufSize))
        let rc = _NSGetExecutablePath(&rawBuf, &bufSize)
        if rc != 0 {
            rawBuf = [CChar](repeating: 0, count: Int(bufSize))
            guard _NSGetExecutablePath(&rawBuf, &bufSize) == 0 else {
                return nil
            }
        }
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(&rawBuf, &resolved) != nil {
            let bytes = resolved.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
        let bytes = rawBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Computes SHA-256 of a regular file using `O_NOFOLLOW | O_CLOEXEC` and verifying `S_IFREG`
    /// so an attacker cannot swap the target path with a symlink or special device.
    static func sha256OfFile(atPath path: String) -> String? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Safely reads a bounded regular file with `O_NOFOLLOW | O_CLOEXEC` (rejects symlinks,
    /// FIFOs, device nodes, and oversized files).
    static func readRegularFileSafely(atPath path: String, maxBytes: Int) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        guard st.st_size >= 0 && Int64(st.st_size) <= Int64(maxBytes) else {
            throw POSIXError(.EFBIG)
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                throw POSIXError(.EFBIG)
            }
            data.append(buffer, count: n)
        }
        return data
    }

    /// Runs an absolute-path macOS system binary with a scrubbed minimal environment
    /// (`PATH=/usr/bin:/bin:/usr/sbin:/sbin`, zero `DYLD_*`/secrets) and a strict timeout guard
    /// so hung subprocesses cannot stall admission or sidecar requests.
    static func runTool(
        _ path: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 5.0
    ) -> (exitCode: Int32, output: String) {
        guard path.hasPrefix("/") else {
            return (-1, "Refusing non-absolute executable path")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ProcessExecutor.minimalSystemEnvironment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }

        // Drain pipe concurrently to avoid 64KB buffer deadlock.
        let outputBox = LockedDataBox()
        let drained = DispatchSemaphore(value: 0)
        let readHandle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            outputBox.set(readHandle.readDataToEndOfFile())
            drained.signal()
        }

        if finished.wait(timeout: .now() + max(0.2, timeoutSeconds)) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1.0) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1.0)
            }
            _ = drained.wait(timeout: .now() + 1.0)
            return (-1, "Subprocess timed out after \(timeoutSeconds)s")
        }

        _ = drained.wait(timeout: .now() + 2.0)
        return (process.terminationStatus, String(decoding: outputBox.get(), as: UTF8.self))
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        data = newData
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
