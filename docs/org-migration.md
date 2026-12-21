# Organization Migration Guide (`omniaura` → `ditto-assistant` → `heydittoai`)

This document provides the exact zero-downtime checklist for transferring `mac-runner` from `omniaura/mac-runner` to `ditto-assistant/mac-runner` (and, in a future brand consolidation, to `heydittoai/mac-runner`), along with the Bittensor `SubnetIdentityV3` rationale.

---

## 1. Why Transfer (Not Fork) & Bittensor `SubnetIdentityV3` Dev-Score Rationale

Bittensor's on-chain **`SubnetIdentityV3`** metadata structure exposes a **single** `github_repo` field per subnet (for example, SN118 / Ditto Compute Network). External analytics indexers, validator dashboards, and dev-activity scoring pipelines evaluate subnet engineering velocity primarily from:

1. **The single repository or organization anchored in `SubnetIdentityV3.github_repo`** — splitting core Apple Silicon compute runtime commits across an unrelated GitHub org (`omniaura`) and the subnet org (`ditto-assistant` / `heydittoai`) causes automated dev-score scrapers to miss `mac-runner` commits, PRs, releases, and contributors unless consolidated under the subnet's canonical GitHub organization.
2. **Continuous git history & GitHub transfer redirects** — performing an in-place **GitHub Repository Transfer** (rather than creating a fresh repository or shallow copy) preserves:
   - Full commit history, contributor attribution, PR/issue numbers, releases, tags, and GitHub stars.
   - Automatic permanent HTTP/git redirects from `https://github.com/omniaura/mac-runner` (and `.../releases/download/...`) to the new org **as long as no new repository named `mac-runner` is recreated in the old org**.
3. **Zero-downtime release continuity** — `.github/workflows/release.yml` dynamically uses `${{ github.repository }}` for release uploads and Homebrew Cask URLs, and reads `${{ vars.HOMEBREW_TAP_REPO }}` (defaulting to `omniaura/homebrew-tap`) so releases continue uninterrupted on day one after transfer.

---

## 2. Pre-Transfer Verification

Before clicking **Settings → General → Danger Zone → Transfer ownership**:

- [ ] Confirm no repository named `mac-runner` exists in the destination organization (`ditto-assistant` or `heydittoai`).
- [ ] Confirm you hold **Owner** permissions in both source and destination GitHub organizations (or Admin on the repo + Repo Creation permission in the destination org).
- [ ] Confirm no in-flight `Release` workflow run is executing on `main`.
- [ ] Record the current repository secrets, variables, branch protection rules, and self-hosted runner registrations (GitHub preserves **repository-level** secrets and variables across transfers, **not** organization-level secrets inherited from the old org).

---

## 3. Required GitHub Actions Secrets & Variables

Verify every secret below exists at the **repository level** (or destination **organization level**) immediately after transfer:

### Code Signing & Apple Notarization

| Secret | Scope | Required | Purpose |
| --- | --- | --- | --- |
| `APPLE_CERTIFICATE_BASE64` | Repo or Org | Yes | Base64-encoded `.p12` **Developer ID Application** certificate (Omni Aura LLC). |
| `APPLE_CERTIFICATE_PASSWORD` | Repo or Org | Yes | Password protecting the `.p12` certificate. |
| `APPLE_TEAM_ID` | Repo or Org | Yes | 10-character Apple Developer Team ID. |
| `APPLE_API_KEY_BASE64` | Repo or Org | Yes (preferred) | Base64-encoded App Store Connect `.p8` API key for `xcrun notarytool`. |
| `APPLE_API_KEY_ID` | Repo or Org | Yes (preferred) | App Store Connect API Key ID. |
| `APPLE_API_ISSUER_ID` | Repo or Org | Yes (preferred) | App Store Connect API Issuer UUID. |
| `APPLE_ID` | Repo or Org | Optional fallback | Apple ID email if API key notarization is not configured. |
| `APPLE_ID_PASSWORD` | Repo or Org | Optional fallback | App-specific password for fallback notarization. |

### Release, Homebrew Tap, Runner Fallback & CLA

| Secret / Variable | Kind | Required | Purpose |
| --- | --- | --- | --- |
| `HOMEBREW_TAP_GITHUB_TOKEN` | Secret | Yes | Fine-grained PAT (or GitHub App token) with `Contents: Read and write` on the target Homebrew tap repository (`${{ vars.HOMEBREW_TAP_REPO }}`). Must be re-scoped if moving to a new org's tap repo. |
| `RUNNER_TOKEN` | Secret | Recommended | Fine-grained PAT with `Administration: Read` on the transferred `mac-runner` repo for `mikehardy/runner-fallback-action` (falls back to `macos-latest` if omitted). |
| `CLA_INTERNAL_MEMBER_IDS` | Secret | Recommended | JSON array of numeric GitHub user IDs (e.g. `[12345, 67890]`) for internal team members with private org membership so `.github/workflows/cla.yml` exempts them. |
| `HOMEBREW_TAP_REPO` | **Repository Variable** (`vars`) | Optional | Target Homebrew tap repository in `owner/repo` format. Defaults to `omniaura/homebrew-tap` if unset. Set to `ditto-assistant/homebrew-tap` (or `heydittoai/homebrew-tap`) when switching taps. |

---

## 4. Zero-Downtime Transfer Procedure

1. **Transfer the repository in GitHub:**
   - In `omniaura/mac-runner` → **Settings → General → Danger Zone → Transfer**.
   - Select destination org (`ditto-assistant`, or later `heydittoai`).
   - **Do NOT** create a placeholder repo named `mac-runner` under `omniaura` afterward—leaving the name unclaimed keeps GitHub's permanent URL and release download redirects active for all existing Homebrew users and `git` remotes.
2. **Audit secrets & variables in destination org:**
   - Re-add any secrets that were previously **org-level** in `omniaura` (`APPLE_CERTIFICATE_*`, `APPLE_API_KEY_*`, `APPLE_TEAM_ID`, `HOMEBREW_TAP_GITHUB_TOKEN`, `RUNNER_TOKEN`, `CLA_INTERNAL_MEMBER_IDS`).
   - Verify **Settings → Actions → General → Workflow permissions** allows `GITHUB_TOKEN` read/write (or explicit workflow `permissions:` blocks, which `release.yml` and `cla.yml` already declare).
3. **Re-verify branch protection rules on `main`:**
   - Require `Build & Test` (`.github/workflows/ci.yml`) and `cla/accepted` (`.github/workflows/cla.yml`) status checks on PRs targeting `main`.
4. **Re-register any self-hosted `mac-runner` CI runners (if repo-scoped):**
   - If using `mac-runner` itself for `select-runner`, re-register the runner against the new repository (`mac-runner add ditto-assistant/mac-runner --name mac-runner`) and update `RUNNER_TOKEN` to point to the transferred repository.
5. **Update in-app update checker owner (follow-up PR):**
   - Update the default `owner:` parameter in `Sources/Services/UpdateChecker.swift` (currently `"omniaura"`) to the new org (GitHub redirects API calls in the interim, so existing installed versions keep receiving updates without interruption).
   - **Keep `CFBundleIdentifier` (`com.omniaura.mac-runner`) unchanged** unless executing a planned preferences/Keychain/Secure Enclave migration—changing the bundle ID resets macOS TCC permissions and Keychain access groups for existing users.

---

## 5. Homebrew Cask & Tap Migration

### Phase A: Immediate (Zero User Disruption)

- Leave `vars.HOMEBREW_TAP_REPO` unset (defaults to `omniaura/homebrew-tap`) until the new org's tap is live.
- On the very next release after transferring `omniaura/mac-runner` → `ditto-assistant/mac-runner`, `.github/workflows/release.yml` automatically:
  1. Rewrites `url`, `homepage`, and help URL in `Casks/mac-runner.rb` to `https://github.com/${{ github.repository }}/...`.
  2. Uploads `MacRunner-<version>.zip` and `MacRunner-<version>.dmg` to `https://github.com/${{ github.repository }}/releases`.
  3. Pushes the updated `Casks/mac-runner.rb` to `${{ vars.HOMEBREW_TAP_REPO || 'omniaura/homebrew-tap' }}`.
- Existing users running `brew upgrade --cask mac-runner` continue working transparently.

### Phase B: Switching to the New Org's Tap (e.g. `ditto-assistant/homebrew-tap`)

1. Create `<new-org>/homebrew-tap` with `Casks/mac-runner.rb` copied from this repository.
2. Update `HOMEBREW_TAP_GITHUB_TOKEN` to grant `Contents: Read and write` on `<new-org>/homebrew-tap`.
3. Set repository variable `HOMEBREW_TAP_REPO` = `<new-org>/homebrew-tap` (e.g. `ditto-assistant/homebrew-tap` or `heydittoai/homebrew-tap`).
4. Update `README.md` install instructions (`brew install --cask <new-org>/tap/mac-runner`) and optionally add a deprecation notice in `omniaura/homebrew-tap` pointing users to the new tap.
5. Trigger a patch release (or `workflow_dispatch` on `Release`) and verify:
   ```bash
   brew update
   brew info --cask <new-org>/tap/mac-runner
   ```

---

## 6. Post-Transfer Validation Checklist

- [ ] `gh release list --repo <new-org>/mac-runner` returns all historical releases.
- [ ] Old URL `curl -fsSI https://github.com/omniaura/mac-runner/releases/latest` returns `301`/`302` redirecting to `<new-org>/mac-runner`.
- [ ] Manual `workflow_dispatch` on `.github/workflows/cla.yml` sets `cla/accepted` status cleanly on an open PR.
- [ ] Next `feat:`/`fix:` merge to `main` builds a universal binary, signs with Developer ID + Hardened Runtime, notarizes, staples, uploads to `<new-org>/mac-runner`, and updates `Casks/mac-runner.rb` in the configured Homebrew tap.
- [ ] Update Bittensor `SubnetIdentityV3.github_repo` (if applicable) once the destination org is finalized.
