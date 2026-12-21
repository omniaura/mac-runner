# Tier 2 Confidential Bidirectional Security on Apple Silicon

`mac-runner` enforces bidirectional, fail-closed security on Apple Silicon Macs so that:

- **Operators cannot inspect or tamper with renter workloads** ("Operators can't fuck with renters")
- **Renters cannot escape into the host, scan the operator's LAN, or abuse the operator's IP** ("Renters can't fuck with operators")

This architecture is org-agnostic and 100% backward-compatible with existing GitHub Actions runner workflows (`tier1` remains the default when no confidential tier is configured).

---

## 1. Bidirectional Threat Model & Honest Apple Silicon Hardware Boundaries

### Security Tiers

| Tier | Config / CLI Value | Admission Gates | Intended Deployment |
|---|---|---|---|
| **Tier 1 (Standard)** | `tier1` (`1`) | APFS CoW ephemeral VMs, zero host folder mounts, zero clipboard sharing, `pf` RFC1918/CGNAT/multicast/link-local/mDNS blocking, 2-VM Apple Silicon slot ceiling. | Self-hosted CI runners & trusted compute. |
| **Tier 2 (Confidential)** | `tier2` (`2`) | All Tier 1 controls **plus** SIP strictly enabled (`csr_get_active_config == 0`), SSV sealed root snapshot, Full Security boot policy (explicit fail on Reduced/Permissive), valid Developer ID + Hardened Runtime (`get-task-allow` absent/false), `PT_DENY_ATTACH` + `P_TRACED` anti-tamper, Secure Enclave P-256 attestation key, zero host inspection surfaces (no serial console logs, no framebuffer/HID/audio capture), in-guest encrypted RAM scratch volume, in-guest E2E X25519+ChaCha20-Poly1305 tunnel, zeroizing `secureWipe` on teardown. | Multi-tenant confidential Mac compute nodes. |
| **Tier 2 Strict (MDM)** | `tier2-mdm` (`2-mdm`) | All Tier 2 Confidential controls **plus** Apple Business Manager (ABM) / ADE supervision, valid Apple Enterprise / Managed Device Attestation (ACME) X.509 certificate chain, and pinned Developer ID Team ID. | Managed colocation / datacenter Mac Mini fleets. |

### Protections Enforced

1. **Protecting Renters from Operators:**
   - **Host OS Integrity (`HostSecurityVerifier`):** Direct Darwin kernel `csr_get_active_config` (`== 0`, zero relaxed CSR bits) cross-checked with `csrutil status`, `csrutil authenticated-root status` + sealed read-only APFS root snapshot check, and IOKit `IODeviceTree:/chosen` / `bputil -d` boot security inspection.
   - **Binary Integrity & Anti-Tamper (`AntiTamperGuard`):** `Security.framework` self-verification (`SecCodeCopySelf`, `SecCodeCheckValidityWithErrors`, `SecCodeCopySigningInformation`) verifying Hardened Runtime (`kSecCodeSignatureRuntime`) and strict absence of `com.apple.security.get-task-allow`. Runtime `PT_DENY_ATTACH` (`ptrace(31, 0, 0, 0)`) and continuous `sysctl` `P_TRACED` checks before admission and during active leases; debugger detection mid-lease immediately force-terminates all active Tier 2 VMs and zeroizes ephemeral storage.
   - **Zero Host Inspection Surfaces (`VirtualizationFrameworkVMDriver` + `VMSecurityPolicy.tier2Confidential`):** Zero `directorySharingDevices`, zero `serialPorts` logging to host, zero `graphicsDevices` / `keyboards` / `pointingDevices` / `audioDevices` framebuffer capture.
   - **Host-Blind In-Guest E2E Channel (`ConfidentialSession`):** Ephemeral X25519 + HKDF-SHA256 + ChaCha20-Poly1305 session established directly between the tenant and the guest VM inside guest RAM. The host (`ConfidentialHostRelay`) holds zero keys and forwards only authenticated opaque ciphertext envelopes with monotonic sequence enforcement.
   - **In-Guest Encrypted Storage & Secure Wipe (`ConfidentialGuestBootstrap` + `APFSCloneManager.secureWipe`):** Guest bootstrap disables guest swap to host-backed disk, creates an in-RAM AES-256 encrypted ephemeral scratch volume whose key lives solely in guest RAM, and zeroizes ephemeral VM disk headers/metadata (or full small files) before unlinking on teardown and crash-recovery orphan sweeps.

2. **Protecting Operators from Renters:**
   - **Hardware Virtualization Boundary:** Dedicated macOS 14+ guest VMs via Apple `Virtualization.framework`, capped at Apple Silicon's 2-VM hardware limit with explicit vCPU, memory, and disk quotas.
   - **Hardened Packet Filter (`pf`) Isolation:** Blocks RFC1918 (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `fc00::/7`), RFC6598 CGNAT (`100.64.0.0/10`), multicast (`224.0.0.0/4`, `ff00::/8`), link-local/loopback (`127.0.0.0/8`, `169.254.0.0/16`, `::1/128`, `fe80::/10`), and mDNS (`224.0.0.251/32`, `ff02::fb/128`, UDP/5353).
   - **Mandatory Egress Tunnel Support:** `mode: egress-tunnel` routes all guest outbound traffic via a configured WireGuard/custom interface (`route-to`) with default-deny fallback so renter workloads never exit through the operator's IP.
   - **Host Resource Guards:** Battery, quiet hours, disk pressure, manual pause, and resource alert guards automatically drain or terminate leases.

### Honest Apple Silicon Hardware Boundaries

Unlike AMD SEV-SNP or Intel TDX, Apple Silicon does **not** currently expose hardware-encrypted VM guest RAM (confidential VM memory encryption) to third-party `Virtualization.framework` hypervisors. Consequently:

- A **physically present attacker with unrestricted Recovery Mode access** could reboot a standalone, unmanaged Mac, downgrade boot security to Permissive, disable SIP, or replace the `mac-runner` binary.
- **How Tier 2 mitigates this honestly:**
  - Any downgrade of SIP, SSV, Boot Security, or Hardened Runtime is **cryptographically attested** in the Secure Enclave-signed `AttestationReport` and rejected fail-closed by `LeaseManager` and `Tier2AttestationVerifier`.
  - In **Tier 2 Strict MDM** (`tier2-mdm`), **Apple Business Manager (ABM) + MDM + Recovery Lock** prevents physical/local operators from entering macOS Recovery or altering LocalPolicy without the MDM-escrowed Recovery Lock password, and **Apple Managed Device Attestation (ACME)** cryptographically binds the device's Secure Enclave hardware identity to the MDM certificate chain.
- **Local Development Escape Hatch:** `LeaseManager` supports an explicit `allowUnverifiedLocalDev` flag strictly for local development/testing. Every receipt and attestation report produced under this flag is permanently stamped `"devOverride": true` and **unconditionally rejected** by `Tier2AttestationVerifier`.

---

## 2. Developer ID Signing, Notarization & Hardened Runtime Release Pipeline

For a Mac to pass `mac-runner security-check --tier 2`, the running `mac-runner` binary must be signed with an Apple Developer ID Application certificate with **Hardened Runtime** enabled and **no** `com.apple.security.get-task-allow` entitlement:

1. **Entitlements (`entitlements.release.plist`):**
   - Include `com.apple.security.virtualization` (`true`) for `Virtualization.framework`.
   - Include Keychain / Secure Enclave access group entitlements if shipping as an app bundle.
   - **Strictly omit** `com.apple.security.get-task-allow`, `com.apple.security.cs.disable-library-validation`, and `com.apple.security.cs.allow-dyld-environment-variables`.
2. **Sign with Hardened Runtime + Timestamp:**
   ```bash
   codesign --force --options runtime --timestamp \
     --entitlements entitlements.release.plist \
     --sign "Developer ID Application: <Org Name> (<TEAM_ID>)" \
     .build/release/mac-runner
   ```
3. **Notarize & Staple:**
   ```bash
   xcrun notarytool submit mac-runner.zip \
     --keychain-profile "notary-profile" --wait
   codesign --verify --deep --strict --verbose=2 .build/release/mac-runner
   ```
4. **Publish Binary SHA-256 Digest:**
   ```bash
   shasum -a 256 .build/release/mac-runner
   ```
   Validators pin the published release SHA-256 digests in `Tier2VerificationPolicy.allowedBinarySHA256s` and the release `TEAM_ID` in `expectedTeamID`.

---

## 3. ABM + MDM + Recovery Lock + Managed Device Attestation Provisioning (Colo Mac Minis)

To operate colocation Mac Minis at **`tier2-mdm`** (`SecurityTier.tier2StrictMDM`):

1. **Apple Business Manager (ABM) Enrollment:**
   - Purchase Mac Minis through Apple Business / Authorized Reseller linked to your ABM Organization ID (or enroll via Apple Configurator for Apple Silicon).
   - Assign devices to your MDM server for **Automated Device Enrollment (ADE/DEP)** with non-removable MDM profile supervision (`Enrolled via DEP: Yes`).
2. **Recovery Lock & Boot Security Policy:**
   - Push an MDM `SetRecoveryLock` command with a high-entropy password escrowed solely in your MDM/HSM (never shared with colo hands).
   - Verify LocalPolicy remains at **Full Security** with SIP and SSV enabled.
3. **Managed Device Attestation (ACME):**
   - Deploy an MDM `com.apple.security.acme` payload with `Attest: true` and `HardwareBound: true` so the Mac Mini's Secure Enclave generates an unexportable keypair and obtains an Apple Enterprise Hardware Attestation X.509 certificate chain from your ACME CA.
   - Export the leaf + intermediate chain (PEM/DER) and your pinned CA root certificate to the host and validate via:
     ```bash
     mac-runner security-check --tier 2-mdm \
       --expected-team-id <TEAM_ID> \
       --mdm-cert /etc/mac-runner/mdm-attestation-chain.pem \
       --mdm-root /etc/mac-runner/acme-root-ca.pem \
       --json
     ```
4. **Declarative Config (`.mac-runner.yml`):**
   ```yaml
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
   ```

---

## 4. Validator Verification Flow (`ditto-subnet` Integration)

Before dispatching a confidential lease to a Mac compute node, a validator or renter performs the following challenge-response verification:

1. **Issue Fresh Challenge Nonce:** Generate a cryptographically random 128-bit+ `challengeNonce`.
2. **Request Signed Attestation:** The node runs `mac-runner attest --challenge <nonce> --tier 2 --json` (or calls `ComputeNode.probe(challengeNonce:)`), returning a Secure Enclave-signed `AttestationReport` containing:
   - `nodeId`, `timestamp`, `challengeNonce`, `hardwareFingerprint`, `capabilitiesDigest`, `keyBacking`
   - `securityTier`, `tier2Eligible`, `runnerBinarySHA256`, `blockingReasons`, `devOverride`
   - Full `hostSecurityPosture` (`sip`, `ssv`, `bootSecurity`, `codeSignature`, `debuggerAttached`, `mdm`, `secureEnclaveKeyBacked`, `vmLockdownCompliant`)
3. **Verify via `Tier2AttestationVerifier`:**
   ```swift
   let policy = Tier2VerificationPolicy(
       requiredTier: .tier2Confidential, // or .tier2StrictMDM
       maxReportAgeSeconds: 300,
       requireSecureEnclaveKey: true,
       requireVerifiedFullBootSecurity: true,
       expectedTeamID: "ABCD123456",
       allowedBinarySHA256s: [expectedReleaseSHA256],
       rejectDevOverrides: true
   )

   let verdict = Tier2AttestationVerifier.verify(
       report,
       policy: policy,
       expectedChallenge: expectedNonce
   )
   guard verdict.isValid else {
       // Reject node; inspect verdict.failureReasons
   }
   ```
4. **Independent Re-Evaluation:** `Tier2AttestationVerifier` **never** blindly trusts `report.payload.tier2Eligible`. It verifies the ECDSA-P256-SHA256 signature, binds `nodeId` to the public key fingerprint, validates timestamp freshness and challenge nonce, rejects `devOverride == true`, confirms `keyBacking == .secureEnclave`, checks `runnerBinarySHA256` against the allowlist, and independently re-runs every SIP/SSV/Boot/Hardened-Runtime/anti-tamper/MDM gate on the signed `hostSecurityPosture`.
5. **Establish In-Guest E2E Session:** Once admitted, the guest VM emits a `ConfidentialGuestHandshake` from inside guest RAM; the tenant responds with `ConfidentialTenantHandshake` and exchanges all workload secrets/payloads/outputs inside ChaCha20-Poly1305 `ConfidentialEnvelope`s that the host can only forward blindly.
