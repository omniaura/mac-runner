# Security Policy

Mac Runner (`ditto-assistant/mac-runner`) enforces bidirectional, fail-closed security on Apple Silicon Macs—protecting both multi-tenant compute renters and Mac host operators—alongside isolated self-hosted GitHub Actions runner workflows.

---

## Mandatory Private Reporting Channel (GitHub PVR)

**ALL** security vulnerabilities, pentest findings, and Bittensor SN118 `mac_runner_security` Proof-of-Product-Impact (PoPI) submissions **MUST** be submitted privately via **GitHub Private Vulnerability Reporting (PVR)**:

> **Report a vulnerability privately:**  
> https://github.com/ditto-assistant/mac-runner/security/advisories/new

- **NEVER** open public GitHub issues, public pull requests, public discussions, or public fork branches containing exploits, proof-of-concept payloads, or details of unpatched vulnerabilities.
- Public disclosure of an unpatched vulnerability—including pushing an exploit or fix branch to a public fork—immediately disqualifies a submission from SN118 `mac_runner_security` PoPI credit.

---

## Bittensor SN118 `mac_runner_security` PoPI Track

`ditto-assistant/mac-runner` is a live target repository for the Bittensor Subnet 118 (Ditto Compute Network) **`mac_runner_security`** PoPI track:

- **Emission Bucket:** `800 bps` (`8%` of subnet emissions), distributed with a power-law taper.
- **Live Track Metadata & Already Shipped Catalog:**
  - Live track skill & rubric: `https://platform-api.heyditto.ai/api/v1/public/popi/tracks/mac_runner_security/SKILL.md`
  - Already Shipped Catalog (check before auditing/submitting to avoid duplicates): `https://platform-api.heyditto.ai/api/v1/public/popi/capabilities?track=mac_runner_security`
  - Security policy endpoint: `https://platform-api.heyditto.ai/api/v1/public/popi/security-policy`
  - All PoPI tracks: `https://platform-api.heyditto.ai/api/v1/public/popi/tracks`
- **Autonomous Coding Agents:** See [`.agents/skills/sn118-security-popi/SKILL.md`](.agents/skills/sn118-security-popi/SKILL.md) for the machine-readable agent workflow.

### Severity Tiers & Credit Schedule

| Tier | Credits | Severity | Qualification Criteria |
| --- | ---: | --- | --- |
| **T1** | **1 credit** | Low / Medium | Verified defense-in-depth hardening fix accompanied by a deterministic regression test. |
| **T2** | **3 credits** | High | Verified High-severity vulnerability + reproducible PoC + fix (for example: loopback `mac-runner sidecar` auth/CSRF or DNS-rebinding bypass, `pf` or userspace network bridge isolation leak, host-integrity or Secure Enclave attestation spoofing, or a concurrency/cross-process race bypassing the Apple Silicon 2-VM cap). |
| **T3** | **8 credits** | Critical | Verified Critical Tier 2 Confidential isolation bypass / `Virtualization.framework` VM isolation escape / operator-reads-renter-memory or renter-escapes-to-host vulnerability + reproducible PoC + fix. |

---

## Required PVR Advisory Submission Fields

To be eligible for triage and SN118 `mac_runner_security` PoPI scoring, your GitHub PVR advisory **MUST** include all of the following:

1. **Miner Identity & Hotkey Binding:**
   - Link your GitHub account to your SN118 hotkey on **https://dittobench.ai**.
   - Include both `miner_hotkey` (SS58) and `miner_coldkey` (SS58) explicitly in the advisory description.
2. **Claimed Tier & Affected Components:**
   - State the claimed tier (`T1`, `T2`, or `T3`).
   - List the exact affected components, symbols, and repository file paths (for example, `Sources/Compute/SidecarServer.swift`, `Sources/Compute/HostSecurityVerifier.swift`, `Sources/Compute/NetworkIsolation.swift`, `Sources/Compute/MacOSVMManager.swift`, `Sources/Compute/VMDriver.swift`).
3. **Reproducible Proof of Concept (PoC):**
   - Provide exact commands, a deterministic `swift test` test case, or a self-contained exploit script that reliably reproduces the vulnerability against the current `main` branch.
   - Theoretical, speculative, or non-reproducible reports are rejected.
4. **Optional Fix PR on the Advisory's Private Temporary Fork + CLA v1:**
   - You may submit a minimal fix and regression test using the PVR advisory's **private temporary fork** (never a public fork or public PR).
   - External contributors must accept the [Ditto Contributor License Agreement (v1)](CLA.md) by posting this exact comment from the submitting GitHub account **on the advisory-fork pull request itself** (the CLA check scans PR comments, not advisory comments):
     ```text
     I agree to the Ditto Contributor License Agreement (v1).
     ```
5. **Pre-Submission Duplicate Check:**
   - Confirm you checked both the live Already Shipped Catalog (`https://platform-api.heyditto.ai/api/v1/public/popi/capabilities?track=mac_runner_security`) and the live track skill (`https://platform-api.heyditto.ai/api/v1/public/popi/tracks/mac_runner_security/SKILL.md`), as well as [`docs/security-audit-log.md`](docs/security-audit-log.md), so your submission is not a duplicate of an already-shipped fix or capability.

### Copy-Paste PVR Description Template

```markdown
## Miner Identity
- miner_hotkey: <SS58_HOTKEY>
- miner_coldkey: <SS58_COLDKEY>
- dittobench.ai GitHub link confirmed: yes

## Classification
- Claimed tier: T1 | T2 | T3
- Affected component(s): <e.g., SidecarServer / HostSecurityVerifier / NetworkIsolation / MacOSVMManager / VMDriver>
- Affected file path(s): <e.g., Sources/Compute/...>
- Duplicate check completed against live capabilities catalog & docs/security-audit-log.md: yes

## Vulnerability Summary & Impact
<Concise root cause and concrete security impact against Mac Runner's threat model.>

## Reproducible PoC
<Exact commands, Swift XCTest case, or self-contained script demonstrating reproduction on main.>

## Proposed Fix & Regression Test (Optional Private Temporary Fork PR)
<Summary of minimal patch and verification via `swift test --disable-sandbox`.>

## CLA v1 Acceptance
I agree to the Ditto Contributor License Agreement (v1).
```

---

## Architecture & In-Scope Security Boundaries

Mac Runner's security architecture is documented in [`docs/tier2-confidential-mac.md`](docs/tier2-confidential-mac.md) and [`docs/security-audit-log.md`](docs/security-audit-log.md). Primary in-scope security surfaces include:

- **Apple Silicon `Virtualization.framework` Tier 2 Isolation (`tier2` / `tier2-mdm`):** VM device lockdown (`VMDriver.swift`), zero host folder mounts / serial / framebuffer / HID / audio inspection surfaces, ephemeral APFS CoW disk cloning and `secureWipe` (`APFSCloneManager.swift`), and in-guest E2E X25519 + HKDF-SHA256 + ChaCha20-Poly1305 `ConfidentialSession` (`ConfidentialSession.swift`).
- **2-VM Hardware Cap & Lease Concurrency:** Intra-process and cross-process enforcement of Apple Silicon's 2-concurrent-macOS-VM slot ceiling (`MacOSVMManager.swift`, `ComputeNode.swift`) and host CPU/RAM/disk/thermal guardrails (`HostGuardrails.swift`).
- **Host Integrity, Anti-Tamper & Secure Enclave Attestation:** `HostSecurityVerifier.swift` (SIP `csr_get_active_config == 0`, SSV sealed root snapshot, Full Security boot policy, Developer ID + Hardened Runtime self-verification, MDM/ACME X.509 chain verification), `AntiTamperGuard.swift` (`PT_DENY_ATTACH`, `P_TRACED`), and `HardwareAttestation.swift` (`AttestationReport`, `Tier2AttestationVerifier`).
- **Sidecar Daemon & Local IPC Auth:** `SidecarServer.swift` loopback binding, bearer token validation, constant-time auth, anti-CSRF / `Origin` / `Sec-Fetch-Site` / DNS-rebinding `Host` checks, HTTP smuggling / Slowloris defenses, and PID-reuse-safe parent watchdog.
- **Network Isolation & Egress Lockdown:** `NetworkIsolation.swift` (`pf` anchor rules blocking RFC1918, CGNAT, loopback/link-local, `(self)`, multicast, mDNS, IPv4-mapped IPv6, and non-tunnel DNS leaks) and `UserspaceNetworkBridge.swift` / `WorkerDaemon.swift` (`ditto_relay` egress policy and fail-closed `direct_residential` rejection).
- **Worker Sandbox, Owner Desktop & Runner Isolation:** `WorkerSandbox.swift` (Seatbelt `.sb` profile and `_dittocompute` isolation), `OwnerDesktopController.swift` (strictly forbidden in `public_pool`, loopback-only in `owner_only`), `UserIsolationService.swift`, `ContainerIsolationService.swift`, `RunnerInstaller.swift`, and `DeclarativeConfig.swift`.

---

## Coordinated Disclosure Policy & Embargo

- **Strict Embargo:** All reported vulnerabilities remain under strict embargo until a fix is merged to `main` and a signed, notarized release (Developer ID + Hardened Runtime) has shipped.
- **Private Remediation:** Maintainers triage advisories directly inside the GitHub PVR thread and collaborate on fixes via the advisory's private temporary fork.
- **Credit & Publication:** Once the patched and notarized release is published, the GitHub Security Advisory may be published and SN118 PoPI credits are awarded according to the live track rubric.

---

## Out of Scope

The following are out of scope and will not receive security bounty or SN118 PoPI credit:

- **Social engineering, phishing, or physical theft** of operator credentials or hardware.
- **Denial-of-Service (DoS) without security impact** (e.g., volumetric network flooding or exhausting resources on a host you already control without bypassing an isolation, quota, or privilege boundary).
- **Theoretical, speculative, or non-reproducible findings** without a working PoC.
- **Already-shipped capabilities or previously fixed vulnerabilities** listed in the live Already Shipped Catalog (`https://platform-api.heyditto.ai/api/v1/public/popi/capabilities?track=mac_runner_security`) or [`docs/security-audit-log.md`](docs/security-audit-log.md).
- **Known Apple Silicon hardware boundaries** explicitly documented in [`docs/tier2-confidential-mac.md`](docs/tier2-confidential-mac.md):
  - Apple Silicon does not currently expose hardware-encrypted VM guest RAM (comparable to AMD SEV-SNP / Intel TDX) to third-party `Virtualization.framework` hypervisors; physical Recovery Mode tampering on an unmanaged standalone Mac is mitigated via Secure Enclave attestation rejection and `tier2-mdm` (ABM + MDM + Recovery Lock + Managed Device Attestation).
  - The explicit local-development flag `allowUnverifiedLocalDev` (which permanently stamps `"devOverride": true` and is unconditionally rejected by `Tier2AttestationVerifier`).
- **Vulnerabilities in third-party upstream software** unless triggered by an exploitable bug or misconfiguration in `mac-runner` itself.
- **Self-hosted runner Mode 1 ("No Isolation")** behavior where CI workflows intentionally run directly as the operator's current user.

---

## Licensing & Contributor Terms

Mac Runner is licensed under the **Business Source License 1.1 (BSL 1.1)** with **Omni Aura LLC** as Licensor (Change Date: `2030-12-21`, converting to **Apache License, Version 2.0**) — see [LICENSE](LICENSE) and [NOTICE](NOTICE). All external code contributions, including security patches submitted on PVR private temporary forks, require accepting the [Ditto Contributor License Agreement (v1)](CLA.md).
