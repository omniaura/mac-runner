#!/usr/bin/env bash
set -euo pipefail

# Checks that RunnerInstaller.fallbackRunnerVersion is not stale compared to
# the latest published actions/runner release and that its pinned SHA-256
# checksums match the official GitHub release notes.
#
# Environment variables:
#   MAX_MINOR_BEHIND       Maximum allowed minor-version lag before failing (default: 5)
#   WARN_MINOR_BEHIND      Minor-version lag threshold for a CI warning (default: 2)
#   GITHUB_TOKEN           Optional token for authenticated GitHub API requests
#   INSTALLER_FILE         Path to RunnerInstaller.swift (default: Sources/Services/RunnerInstaller.swift)
#   LATEST_RELEASE_JSON    Optional path to local JSON fixture for offline testing
#   FALLBACK_RELEASE_JSON  Optional path to local JSON fixture for fallback release checksum verification

MAX_MINOR_BEHIND="${MAX_MINOR_BEHIND:-5}"
WARN_MINOR_BEHIND="${WARN_MINOR_BEHIND:-2}"
INSTALLER_FILE="${INSTALLER_FILE:-Sources/Services/RunnerInstaller.swift}"

if [ ! -f "$INSTALLER_FILE" ]; then
  echo "::error::RunnerInstaller.swift not found at $INSTALLER_FILE"
  exit 1
fi

python3 - "$INSTALLER_FILE" "$MAX_MINOR_BEHIND" "$WARN_MINOR_BEHIND" <<'PY'
import json
import os
import re
import sys
import urllib.request

installer_path = sys.argv[1]
max_minor_behind = int(sys.argv[2])
warn_minor_behind = int(sys.argv[3])

with open(installer_path, "r", encoding="utf-8") as f:
    source = f.read()

version_match = re.search(
    r'static\s+let\s+fallbackRunnerVersion\s*=\s*"(\d+)\.(\d+)\.(\d+)"',
    source,
)
if not version_match:
    print(f"::error::Could not parse fallbackRunnerVersion from {installer_path}")
    sys.exit(1)

fb_major, fb_minor, fb_patch = map(int, version_match.groups())
fallback_version = f"{fb_major}.{fb_minor}.{fb_patch}"

pinned_checksums = {}
for swift_case, platform in [
    ("osxArm64", "osx-arm64"),
    ("osxX64", "osx-x64"),
    ("linuxArm64", "linux-arm64"),
]:
    m = re.search(rf'\.{swift_case}\s*:\s*"([0-9a-fA-F]{{64}})"', source)
    if not m:
        print(f"::error::Missing pinned fallback SHA-256 for .{swift_case} in {installer_path}")
        sys.exit(1)
    pinned_checksums[platform] = m.group(1).lower()

headers = {
    "Accept": "application/vnd.github+json",
    "User-Agent": "mac-runner-ci",
}
token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
if token:
    headers["Authorization"] = f"Bearer {token}"

def fetch_json(url: str) -> dict:
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))

def load_json_file(path: str) -> dict:
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)

latest_json_path = os.environ.get("LATEST_RELEASE_JSON")
if latest_json_path:
    latest_release = load_json_file(latest_json_path)
else:
    latest_release = fetch_json("https://api.github.com/repos/actions/runner/releases/latest")

latest_tag = latest_release.get("tag_name", "").strip()
latest_match = re.match(r"^v?(\d+)\.(\d+)\.(\d+)$", latest_tag)
if not latest_match:
    print(f"::error::Unexpected actions/runner latest tag: {latest_tag!r}")
    sys.exit(1)

lt_major, lt_minor, lt_patch = map(int, latest_match.groups())
latest_version = f"{lt_major}.{lt_minor}.{lt_patch}"

print(f"Pinned fallbackRunnerVersion: {fallback_version}")
print(f"Latest actions/runner release: {latest_version}")

# Verify pinned checksums against the official release for fallbackRunnerVersion.
fallback_json_path = os.environ.get("FALLBACK_RELEASE_JSON")
if fallback_json_path:
    fb_release = load_json_file(fallback_json_path)
elif latest_json_path and fallback_version != latest_version:
    fb_release = None
elif fallback_version == latest_version:
    fb_release = latest_release
else:
    fb_release = fetch_json(f"https://api.github.com/repos/actions/runner/releases/tags/v{fallback_version}")

if fb_release is not None:
    fb_body = fb_release.get("body") or ""
    for platform, pinned_hash in pinned_checksums.items():
        pattern = (
            rf"<!--\s*BEGIN\s+SHA\s+{re.escape(platform)}\s*-->\s*"
            rf"([0-9a-fA-F]{{64}})\s*"
            rf"<!--\s*END\s+SHA\s+{re.escape(platform)}\s*-->"
        )
        matches = re.findall(pattern, fb_body)
        if len(matches) != 1:
            print(f"::error::Could not verify official SHA-256 for {platform} in actions/runner v{fallback_version} release notes")
            sys.exit(1)
        official_hash = matches[0].lower()
        if pinned_hash != official_hash:
            print(
                f"::error::Pinned fallback SHA-256 for {platform} ({pinned_hash}) does not match "
                f"actions/runner v{fallback_version} ({official_hash})"
            )
            sys.exit(1)
    print(f"Verified pinned SHA-256 checksums for actions/runner v{fallback_version}.")

if lt_major > fb_major:
    print(
        f"::error::fallbackRunnerVersion ({fallback_version}) is a major version behind "
        f"latest actions/runner ({latest_version}). Please update fallbackRunnerVersion and fallbackChecksums."
    )
    sys.exit(1)

minor_behind = lt_minor - fb_minor if lt_major == fb_major else 0
if minor_behind > max_minor_behind:
    print(
        f"::error::fallbackRunnerVersion ({fallback_version}) is {minor_behind} minor versions behind "
        f"latest actions/runner ({latest_version}) (max allowed: {max_minor_behind}). "
        f"Update fallbackRunnerVersion and fallbackChecksums in {installer_path}."
    )
    sys.exit(1)
elif minor_behind >= warn_minor_behind:
    print(
        f"::warning::fallbackRunnerVersion ({fallback_version}) is {minor_behind} minor versions behind "
        f"latest actions/runner ({latest_version}). Consider bumping it soon."
    )
else:
    print(
        f"fallbackRunnerVersion ({fallback_version}) is up to date "
        f"({minor_behind} minor versions behind latest {latest_version}, max {max_minor_behind})."
    )
PY
