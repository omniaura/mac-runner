---
name: sn118-security-popi
description: Audit ditto-assistant/mac-runner for Bittensor SN118 mac_runner_security PoPI (800 bps / 8% pool), verify live rules and already-shipped capabilities, run Swift security tests, and package reproducible PoCs and minimal fixes exclusively for GitHub Private Vulnerability Reporting (PVR).
---

# SN118 Mac Runner Security PoPI Skill

Use this skill when auditing `ditto-assistant/mac-runner` for vulnerabilities or defense-in-depth hardening fixes targeting the **Bittensor SN118 `mac_runner_security` PoPI track** (`800 bps` / `8%` emission bucket, power-law taper).

> **HARD SECURITY RULE — PRIVATE SUBMISSION ONLY:**
> **NEVER** open a public GitHub issue, open a public pull request, post in public discussions, or `git push` any exploit, PoC, regression test exposing an unpatched bug, or unpatched security fix to `origin` or any public fork.
> **ALL** findings and fixes MUST be submitted exclusively through **GitHub Private Vulnerability Reporting (PVR)**:
> `https://github.com/ditto-assistant/mac-runner/security/advisories/new`

---

## 1. Fetch Live Track Rules, Rubric & Already Shipped Catalog

Always fetch the live endpoints before auditing so you operate against current scoring rules and avoid duplicate work:

```bash
# 1. All live SN118 PoPI tracks and target repositories
curl -fsSL "https://platform-api.heyditto.ai/api/v1/public/popi/tracks"

# 2. Live mac_runner_security track skill & rubric
curl -fsSL "https://platform-api.heyditto.ai/api/v1/public/popi/tracks/mac_runner_security/SKILL.md"

# 3. Live Already Shipped Catalog (MUST check before auditing/submitting to avoid duplicates)
curl -fsSL "https://platform-api.heyditto.ai/api/v1/public/popi/capabilities?track=mac_runner_security"

# 4. Live PoPI security disclosure & embargo policy
curl -fsSL "https://platform-api.heyditto.ai/api/v1/public/popi/security-policy"
```

Also read the repository's local baseline documents before hunting:
- `SECURITY.md` — PVR intake rules, severity tiers, required fields, embargo, and out-of-scope boundaries.
- `docs/tier2-confidential-mac.md` — Bidirectional Tier 1 / Tier 2 / Tier 2 Strict MDM threat model and honest Apple Silicon hardware boundaries.
- `docs/security-audit-log.md` — Already-fixed Passes 1–6 (25 findings) so you do not re-report patched issues.
- `CLA.md` and `LICENSE` — BSL 1.1 terms (Omni Aura LLC, Change Date `2030-12-21` → Apache-2.0) and CLA v1 acceptance text.
- `AGENTS.md` and `CONTRIBUTING.md` — Conventional Commit hygiene (`fix:` / `feat:` for semantic-release).

### Track Credit Tiers

| Tier | Credits | Severity | Target Evidence |
| --- | ---: | --- | --- |
| **T1** | `1` | Low / Medium | Verified defense-in-depth hardening fix + deterministic regression test. |
| **T2** | `3` | High | Verified High-severity vulnerability + reproducible PoC + fix (e.g., sidecar auth/CSRF bypass, `pf` / egress network leak, host-integrity / attestation spoofing, race bypassing 2-VM cap). |
| **T3** | `8` | Critical | Verified Critical Tier 2 bypass / `Virtualization.framework` VM isolation escape / operator-reads-renter-memory or renter-escapes-to-host vulnerability + reproducible PoC + fix. |

---

## 2. Build & Run the Local Swift Test Suite

Match CI (`.github/workflows/ci.yml`) when verifying baseline behavior and regression tests:

```bash
ulimit -n 65536 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
swift build --disable-sandbox
swift test --disable-sandbox
```

Targeted security test suites you can run rapidly while iterating:

```bash
swift test --disable-sandbox --filter Tier2ConfidentialSecurityTests
swift test --disable-sandbox --filter SecurityRedTeamTests
swift test --disable-sandbox --filter SelfHostableHardeningRedTeamTests
swift test --disable-sandbox --filter SidecarServerTests
swift test --disable-sandbox --filter HardwareAttestationAndProbeTests
swift test --disable-sandbox --filter NetworkIsolationTests
swift test --disable-sandbox --filter MacOSVMTests
swift test --disable-sandbox --filter ComputeNodeLeaseTests
swift test --disable-sandbox --filter OwnerInteractiveDesktopTests
swift test --disable-sandbox --filter WorkerDaemonTests
```

---

## 3. High-Value Security Audit Surface in `Sources/`

Focus on concrete, reproducible invariant violations across Mac Runner's bidirectional trust boundaries:

### A. Attestation, Host Integrity & Anti-Tamper
- `Sources/Compute/HardwareAttestation.swift` — `AttestationPayload`, `AttestationReport`, `Tier2AttestationVerifier`, Secure Enclave P-256 signing, canonical JSON signing bytes, challenge-nonce freshness, `devOverride` rejection, `nodeId` ↔ public key binding, key file permissions.
- `Sources/Compute/HostSecurityVerifier.swift` — Darwin `csr_get_active_config == 0` SIP check, SSV sealed root snapshot verification, Full Security boot policy, `SecCodeCopySelf` / Developer ID + Hardened Runtime checks (absence of `get-task-allow` and dangerous DYLD entitlements), Mach-O SHA-256 (`O_NOFOLLOW`), MDM / ACME X.509 certificate chain validation.
- `Sources/Compute/AntiTamperGuard.swift` — `PT_DENY_ATTACH`, continuous `sysctl` `P_TRACED` debugger detection, mid-lease kill/zeroize trigger.

### B. Sidecar Daemon Auth & Local IPC
- `Sources/Compute/SidecarServer.swift` — Loopback-only binding (`127.0.0.1`), `SidecarAuth` token entropy and constant-time HMAC comparison, `Origin` / `Sec-Fetch-Site` anti-CSRF checks, DNS-rebinding `Host` header pinning, HTTP/1.1 parser smuggling / Slowloris deadline / connection-limit defenses, PID-reuse-safe parent watchdog (`ProcessIdentity`).
- `Sources/Compute/ComputeCLICommands.swift` & `Sources/Services/CLIHandler.swift` — `SIDECAR_TOKEN` handling and scrubbing (`unsetenv`).

### C. Network / `pf` & Userspace Egress Lockdown
- `Sources/Compute/NetworkIsolation.swift` — `pf` anchor rule generation (`PacketFilterRuleGenerator`), interface/endpoint/token validation against `pf` rule or flag injection, RFC1918 / CGNAT / loopback / link-local / `(self)` / multicast / mDNS / IPv4-mapped IPv6 blocking, mandatory `egress-tunnel` DNS leak prevention.
- `Sources/Compute/UserspaceNetworkBridge.swift` & `Sources/Compute/WorkerDaemon.swift` — Raw Ethernet/IP frame parsing (`UserspacePacketFilter`), `ditto_relay` egress enforcement, fail-closed `direct_residential` rejection, relay handshake authentication, API token redaction.

### D. Virtualization, Tier 2 Device Lockdown & Confidential Session
- `Sources/Compute/VMDriver.swift` — `VirtualizationFrameworkVMDriver` and `VMDeviceLockdownPlan` (zero `directorySharingDevices`, `consoleDevices`, `serialPorts`, `socketDevices`, `graphicsDevices`, `keyboards`, `pointingDevices`, `audioDevices`, `usbControllers`, `memoryBalloonDevices` in Tier 2), symlink/containment verification of VM disk/aux/hardware-model paths.
- `Sources/Compute/ConfidentialSession.swift` — In-guest E2E X25519 + HKDF-SHA256 + ChaCha20-Poly1305 session, transcript binding, deterministic monotonic nonces, `memset_s` zeroization, guest bootstrap script injection defenses.
- `Sources/Compute/APFSCloneManager.swift` — APFS CoW cloning (`CLONE_NOFOLLOW`), `0o700`/`0o600` workspace permissions, `secureWipe` symlink-escape protection and full wipe of auxiliary/NVRAM/ephemeral files.
- `Sources/Compute/OwnerDesktopController.swift` — Fail-closed rejection of interactive desktop in `public_pool`, strict `127.0.0.1` loopback binding in `owner_only`, command/URL/application validation.

### E. VM Lifecycle, 2-VM Cap & Host Guardrails
- `Sources/Compute/MacOSVMManager.swift` & `Sources/Compute/ComputeNode.swift` — Apple Silicon 2-concurrent-macOS-VM slot ceiling (`MacOSVMConstants.maxConcurrentMacOSVMs`), actor reentrancy / async suspension races, cross-process `flock` registry locking, `LeaseReceipt` domain separation.
- `Sources/Compute/HostGuardrails.swift` & `Sources/Compute/VMModels.swift` — CPU, memory, per-VM APFS disk quota, thermal pressure drain triggers, and `VMProfile` path/name validation.

### F. Worker Sandbox & Self-Hosted Runner Privilege Boundaries
- `Sources/Compute/WorkerSandbox.swift` — macOS Seatbelt (`.sb`) profile generation, `_dittocompute` unprivileged service user validation, path/endpoint escaping.
- `Sources/Services/UserIsolationService.swift`, `Sources/Services/ContainerIsolationService.swift`, `Sources/Services/RunnerInstaller.swift`, `Sources/Services/DeclarativeConfig.swift`, `Sources/Services/ConfigService.swift`, `Sources/Utilities/ProcessExecutor.swift` — Sudoers staging TOCTOU races, shell/command injection, environment scrubbing (`DYLD_*`, `PATH`), YAML parser limits, and SHA-256 download verification.

### Out-of-Scope Filter (Skip Before Writing a PoC)
Do **not** report:
- Already-shipped capabilities from `GET /api/v1/public/popi/capabilities?track=mac_runner_security` or already-fixed items in `docs/security-audit-log.md`.
- Known Apple Silicon hardware limitations documented in `docs/tier2-confidential-mac.md` (no SEV-SNP/TDX hardware guest RAM encryption on Apple Silicon; `allowUnverifiedLocalDev` / `devOverride: true` dev escape hatch).
- Theoretical findings without a working PoC, social engineering, or pure DoS without security boundary impact.
- Self-hosted runner Mode 1 ("No Isolation") intentionally executing as the current user.

---

## 4. Package a Clean Reproducible PoC + Regression Test + Minimal Patch

Once you discover a novel, reproducible vulnerability (or high-value T1 defense-in-depth hardening gap):

1. **Prove exploitability first:**
   - Write a deterministic, self-contained PoC (preferred: an `XCTest` in `Tests/MacRunnerTests/` that **fails** on unmodified `main` demonstrating the security boundary bypass, or a standalone local reproduction script with exact commands and observed output).
2. **Implement the minimal fix:**
   - Keep the patch strictly scoped to the root cause—no unrelated refactors or formatting churn.
   - Preserve external contract compatibility (for example, `AttestationReport` canonical JSON signing bytes and `mac-runner sidecar` `/v1/*` API contracts).
   - Ensure the new regression test **fails before** your fix and **passes after** your fix.
3. **Verify locally:**
   ```bash
   swift build --disable-sandbox
   swift test --disable-sandbox
   git status
   git diff --stat
   ```
4. **Stage locally ONLY (NEVER push publicly):**
   - Keep your work on a local branch or export a local patch file (e.g., `git diff > /tmp/finding.patch` or `git format-patch -1 HEAD`) strictly for private transfer into the GitHub PVR advisory or its **private temporary fork**.
   - If you commit on the advisory's private temporary fork, use a Conventional Commit subject (`fix(security): ...`) so semantic-release cuts a patched release automatically on merge (see `AGENTS.md` and `CONTRIBUTING.md`).

---

## 5. Submit Exclusively via GitHub Private Vulnerability Reporting (PVR)

### Safety Checklist Before Submitting
- [ ] Confirmed zero pushes to `origin` or any public fork (`git branch -vv`, `git remote -v`).
- [ ] Confirmed no public GitHub issue or public PR was created (`gh issue create` and `gh pr create` are **FORBIDDEN** for vulnerabilities).
- [ ] Checked `GET https://platform-api.heyditto.ai/api/v1/public/popi/capabilities?track=mac_runner_security` and `docs/security-audit-log.md` to rule out duplicates.
- [ ] Confirmed the miner's GitHub account is linked to their SN118 hotkey on `https://dittobench.ai`.
- [ ] Included `miner_hotkey` (SS58), `miner_coldkey` (SS58), claimed tier (`T1` / `T2` / `T3`), affected file paths, reproducible PoC, and CLA v1 acceptance.

### Option A: GitHub PVR Web UI (Recommended)

Open:
`https://github.com/ditto-assistant/mac-runner/security/advisories/new`

Fill in the advisory description using the required structure below. If attaching a fix, create the advisory's **private temporary fork** inside the GitHub PVR workflow and open the fix PR **only inside that private advisory fork**.

### Option B: Private Report via `gh api` (Headless / CLI Agents)

> **Only** use the private vulnerability reporting endpoint (`/security-advisories/reports`). **Never** use `gh issue create`, `gh pr create`, or `git push` to a public repo.

```bash
# Write the advisory markdown body locally first (e.g. /tmp/pvr-body.md), then submit privately:
gh api \
  --method POST \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  /repos/ditto-assistant/mac-runner/security-advisories/reports \
  -f summary="<Short vulnerability title>" \
  -f severity="<low|medium|high|critical>" \
  -F description=@/tmp/pvr-body.md
```

After the private advisory is created and maintainers enable the advisory's **private temporary fork**, push your minimal fix + regression test branch **only** to that private advisory fork remote (never to a public fork) and post the CLA text below **on the advisory-fork pull request itself** (`.github/workflows/cla.yml` scans pull-request comments, not advisory comments):

```text
I agree to the Ditto Contributor License Agreement (v1).
```

### Required PVR Advisory Payload Template

```markdown
## Miner Identity
- miner_hotkey: <SS58_HOTKEY>
- miner_coldkey: <SS58_COLDKEY>
- dittobench.ai GitHub link confirmed: yes

## Classification
- Claimed tier: T1 | T2 | T3
- Affected component(s): <Component / Symbol>
- Affected file path(s): <Sources/...>
- Checked live capabilities catalog & docs/security-audit-log.md: yes

## Root Cause & Security Impact
<Exact invariant violated and concrete attacker capability gained.>

## Reproducible PoC
<Exact commands, Swift XCTest case, or exploit script reproducing the issue on main, plus observed failing output.>

## Minimal Fix & Regression Test
<Summary of patch, unified diff or reference to private temporary fork PR, and `swift test --disable-sandbox` output.>

## CLA v1 Acceptance
I agree to the Ditto Contributor License Agreement (v1).
```

---

## 6. Embargo & Post-Submission Hygiene

- Maintain a **strict embargo** until the fix is merged to `main` and a signed, notarized release ships.
- Delete temporary local exploit artifacts once submitted and never share PoC payloads in public chats, issues, or pull requests.
