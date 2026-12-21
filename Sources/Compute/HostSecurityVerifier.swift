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

    /// Strict Tier 2 requirement: SIP enabled AND raw kernel config == 0 (when readable) AND no relaxed flags.
    var isStrictlyEnabled: Bool {
        isEnabled && (rawConfig == nil || rawConfig == 0) && relaxedFlags.isEmpty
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
    /// (recommended for Apple Enterprise / ACME attestation CAs) or the system trust store.
    static func verifyCertificateChain(
        leafAndIntermediatesData: Data,
        pinnedRootsData: Data? = nil,
        expectedHardwareIdentifier: String? = nil,
        evaluationDate: Date? = nil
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

        let policy = SecPolicyCreateBasicX509()
        var trustRef: SecTrust?
        let createStatus = SecTrustCreateWithCertificates(chain as CFArray, policy, &trustRef)
        guard createStatus == errSecSuccess, let trust = trustRef else {
            return ManagedDeviceAttestationResult(
                isValid: false,
                leafSubjectCommonName: subjectSummary,
                leafSHA256: leafSHA256,
                chainLength: chain.count,
                hardwareBindingVerified: false,
                errorMessage: "SecTrustCreateWithCertificates failed (OSStatus \(createStatus))"
            )
        }

        if let pinnedRootsData {
            let anchors = parseCertificates(from: pinnedRootsData)
            guard !anchors.isEmpty else {
                return ManagedDeviceAttestationResult(
                    isValid: false,
                    leafSubjectCommonName: subjectSummary,
                    leafSHA256: leafSHA256,
                    chainLength: chain.count,
                    hardwareBindingVerified: false,
                    errorMessage: "Pinned root certificate data contained no valid X.509 anchors"
                )
            }
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }

        if let evaluationDate {
            SecTrustSetVerifyDate(trust, evaluationDate as CFDate)
        }

        var cfError: CFError?
        let trusted = SecTrustEvaluateWithError(trust, &cfError)
        guard trusted else {
            let msg = (cfError as Error?)?.localizedDescription ?? "Certificate chain failed X.509 trust evaluation"
            return ManagedDeviceAttestationResult(
                isValid: false,
                leafSubjectCommonName: subjectSummary,
                leafSHA256: leafSHA256,
                chainLength: chain.count,
                hardwareBindingVerified: false,
                errorMessage: msg
            )
        }

        // Verify optional hardware-attestation metadata binding (e.g. device serial, UDID, or node ID
        // encoded in leaf subject summary or DER payload).
        let hardwareBound: Bool
        if let expected = expectedHardwareIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty {
            let inSubject = subjectSummary?.localizedCaseInsensitiveContains(expected) == true
            let inDER = expected.data(using: .utf8).map { leafDER.range(of: $0) != nil } ?? false
            hardwareBound = inSubject || inDER
            if !hardwareBound {
                return ManagedDeviceAttestationResult(
                    isValid: false,
                    leafSubjectCommonName: subjectSummary,
                    leafSHA256: leafSHA256,
                    chainLength: chain.count,
                    hardwareBindingVerified: false,
                    errorMessage: "Attestation leaf certificate does not bind expected hardware identifier '\(expected)'"
                )
            }
        } else {
            hardwareBound = true
        }

        return ManagedDeviceAttestationResult(
            isValid: true,
            leafSubjectCommonName: subjectSummary,
            leafSHA256: leafSHA256,
            chainLength: chain.count,
            hardwareBindingVerified: hardwareBound,
            errorMessage: nil
        )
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
    /// Highest security tier this host satisfies without dev overrides.
    var highestEligibleTier: SecurityTier
    var tier2Eligible: Bool
    var tier2StrictMDMEligible: Bool
    /// Explicit human- and machine-readable reasons blocking Tier 2 (or requested tier) eligibility.
    var blockingReasons: [String]
    /// Explicit reasons blocking Tier 2 Strict MDM eligibility.
    var strictMDMBlockingReasons: [String]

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

        // 3. Apple Silicon Boot Security Policy: Full Security when readable; explicit failure if Reduced/Permissive
        if bootSecurity.isExplicitlyDowngraded {
            reasons.append("boot-security-downgraded:\(bootSecurity.rawValue)")
        }

        // 4. Valid code signature + Hardened Runtime + no get-task-allow
        if !codeSignature.isValid {
            reasons.append("code-signature-invalid")
        }
        if !codeSignature.isHardenedRuntime {
            reasons.append("hardened-runtime-not-enabled")
        }
        if codeSignature.hasGetTaskAllow {
            reasons.append("get-task-allow-entitlement-present")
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
            highestEligibleTier: highest,
            tier2Eligible: tier2OK,
            tier2StrictMDMEligible: strictOK,
            blockingReasons: tier2Reasons,
            strictMDMBlockingReasons: strictReasons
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
        let codeSig = checkCodeSignatureSelf()
        let debuggerAttached = antiTamper.isDebuggerAttached()
        let mdm = checkMDMPosture(
            attestationCertPath: mdmAttestationCertPath,
            pinnedRootCertPath: mdmPinnedRootCertPath,
            expectedHardwareIdentifier: expectedHardwareIdentifier
        )
        let seAvailable = SecureEnclave.isAvailable
        let seKeyBacked: Bool
        if let attestationService, let backing = try? attestationService.keyBacking {
            seKeyBacked = (backing == .secureEnclave)
        } else {
            seKeyBacked = false
        }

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
            vmLockdownCompliant: vmLockdownCompliant,
            expectedTeamID: expectedTeamID
        )
    }

    // MARK: - 1. Direct Kernel SIP Check

    static func checkSIP() -> SIPStatus {
        var kernelConfig: UInt32?
        if let handle = dlopen(nil, RTLD_NOW),
           let sym = dlsym(handle, "csr_get_active_config") {
            let fn = unsafeBitCast(sym, to: CSRGetActiveConfigFn.self)
            var config: UInt32 = 0
            if fn(&config) == 0 {
                kernelConfig = config
            }
        }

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
        let authRootEnabled = res.exitCode == 0 &&
            out.localizedCaseInsensitiveContains("enabled") &&
            !out.localizedCaseInsensitiveContains("disabled")

        // Check `/` mount via statfs + `/sbin/mount` to verify sealed APFS snapshot.
        var rootSource: String?
        var isReadOnlyAPFS = false
        var fs = statfs()
        if statfs("/", &fs) == 0 {
            let fsType = withUnsafePointer(to: &fs.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            let mntFrom = withUnsafePointer(to: &fs.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            rootSource = mntFrom
            let isReadOnly = (Int32(fs.f_flags) & MNT_RDONLY) != 0
            isReadOnlyAPFS = (fsType.lowercased() == "apfs") && isReadOnly
        }

        let mountRes = runTool("/sbin/mount", arguments: [])
        let rootMountLine = mountRes.output
            .split(separator: "\n")
            .first { $0.contains(" on / (") }
            .map(String.init)

        let sealedFlagInMount = rootMountLine?.localizedCaseInsensitiveContains("sealed") == true
        let readOnlyAPFSInMount = rootMountLine.map {
            $0.localizedCaseInsensitiveContains("apfs") && $0.localizedCaseInsensitiveContains("read-only")
        } ?? false

        // On macOS 11+ Apple Silicon, `/` is mounted with `(apfs, sealed, local, read-only, ...)`
        // from a snapshot device (e.g. `/dev/disk3s1s1`).
        let rootSealed = sealedFlagInMount || (authRootEnabled && isReadOnlyAPFS && readOnlyAPFSInMount)

        return SSVStatus(
            authenticatedRootEnabled: authRootEnabled,
            rootMountedFromSealedSnapshot: rootSealed,
            rootMountSource: rootSource,
            statusOutput: out.isEmpty ? nil : out
        )
    }

    // MARK: - 3. Apple Silicon Boot Security Policy Check

    static func checkBootSecurityPolicy() -> (BootSecurityPolicy, String) {
        // Primary: Read IOKit IODeviceTree:/chosen (works without root on Apple Silicon).
        if let ioResult = readIOKitBootSecurityPolicy() {
            return ioResult
        }

        // Secondary fallback: try `bputil -d` (succeeds when running as root; gracefully handles non-root).
        let bp = runTool("/usr/bin/bputil", arguments: ["-d"])
        if bp.exitCode == 0 {
            let lower = bp.output.lowercased()
            if lower.contains("full security") {
                return (.fullSecurity, "bputil")
            } else if lower.contains("reduced security") {
                return (.reducedSecurity, "bputil")
            } else if lower.contains("permissive security") {
                return (.permissiveSecurity, "bputil")
            }
        }

        return (.unreadable, "unreadable (non-root)")
    }

    private static func readIOKitBootSecurityPolicy() -> (BootSecurityPolicy, String)? {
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
            case 2: return (.fullSecurity, "IODeviceTree:/chosen(boot-security)")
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
            return (.fullSecurity, "IODeviceTree:/chosen(effective-security-mode-ap)")
        }

        return nil
    }

    // MARK: - 4. Hardened Runtime & Code Signature Self-Check

    static func checkCodeSignatureSelf() -> CodeSignaturePosture {
        let execPath = currentExecutablePath()
        let binaryDigest = execPath.flatMap { sha256OfFile(atPath: $0) }

        var selfCode: SecCode?
        let copySelfStatus = SecCodeCopySelf(SecCSFlags(), &selfCode)
        guard copySelfStatus == errSecSuccess, let code = selfCode else {
            return CodeSignaturePosture(
                isValid: false,
                isHardenedRuntime: false,
                hasGetTaskAllow: false,
                isAdHocSigned: false,
                teamIdentifier: nil,
                signingIdentifier: nil,
                binarySHA256: binaryDigest,
                executablePath: execPath,
                validationError: "SecCodeCopySelf failed (OSStatus \(copySelfStatus))"
            )
        }

        var validityError: Unmanaged<CFError>?
        let validStatus = SecCodeCheckValidityWithErrors(code, SecCSFlags(), nil, &validityError)
        let isValid = (validStatus == errSecSuccess)
        let errorMsg: String? = isValid
            ? nil
            : ((validityError?.takeRetainedValue() as Error?)?.localizedDescription ?? "SecCodeCheckValidityWithErrors failed (OSStatus \(validStatus))")

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)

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

            if let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] {
                if let gta = entitlements["com.apple.security.get-task-allow"] as? Bool {
                    hasGetTaskAllow = gta
                } else if let gtaNum = entitlements["com.apple.security.get-task-allow"] as? NSNumber {
                    hasGetTaskAllow = gtaNum.boolValue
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
            validationError: errorMsg
        )
    }

    // MARK: - 5. Apple MDM Supervision & Managed Device Attestation

    static func checkMDMPosture(
        attestationCertPath: String? = nil,
        pinnedRootCertPath: String? = nil,
        expectedHardwareIdentifier: String? = nil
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
                let certData = try Data(contentsOf: URL(fileURLWithPath: certPath))
                let rootData = try pinnedRootCertPath.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
                let result = ManagedDeviceAttestationVerifier.verifyCertificateChain(
                    leafAndIntermediatesData: certData,
                    pinnedRootsData: rootData,
                    expectedHardwareIdentifier: expectedHardwareIdentifier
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

    private static func currentExecutablePath() -> String? {
        if let path = Bundle.main.executablePath, !path.isEmpty {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            return URL(fileURLWithPath: arg0).resolvingSymlinksInPath().path
        }
        return nil
    }

    static func sha256OfFile(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 65_536)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func runTool(_ path: String, arguments: [String]) -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
