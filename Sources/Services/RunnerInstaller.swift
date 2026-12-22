import CryptoKit
import Darwin
import Foundation

/// Supported `actions/runner` target platforms downloaded by Mac Runner.
enum RunnerPlatform: String, CaseIterable, Codable, Hashable, Sendable {
    case osxArm64 = "osx-arm64"
    case osxX64 = "osx-x64"
    case linuxArm64 = "linux-arm64"

    static var currentMacOS: RunnerPlatform? {
        #if arch(arm64)
        return .osxArm64
        #elseif arch(x86_64)
        return .osxX64
        #else
        return nil
        #endif
    }

    func assetFilename(version: String) -> String {
        "actions-runner-\(rawValue)-\(version).tar.gz"
    }

    func downloadURL(version: String) -> String {
        "https://github.com/actions/runner/releases/download/v\(version)/\(assetFilename(version: version))"
    }
}

/// Published `actions/runner` release metadata with per-platform SHA-256 checksums.
struct RunnerRelease: Equatable, Codable, Sendable {
    let version: String
    /// Lowercase 64-character hex SHA-256 digests keyed by platform.
    let checksums: [RunnerPlatform: String]

    func checksum(for platform: RunnerPlatform) -> String? {
        checksums[platform]
    }

    func downloadURL(for platform: RunnerPlatform) -> String {
        platform.downloadURL(version: version)
    }
}

/// A download URL paired with its required lowercase SHA-256 digest.
struct RunnerDownloadCandidate: Equatable, Sendable {
    let url: String
    let sha256: String
}

/// Caches SHA-256-verified `actions/runner` tarballs and release metadata under
/// Application Support so bulk runner creation downloads once and concurrent
/// callers share in-flight downloads.
actor RunnerArchiveCache {
    private struct CacheKey: Hashable {
        let platform: RunnerPlatform
        let version: String
    }

    let cacheDirectory: URL
    private let downloadFile: RunnerInstaller.FileDownloader
    private let invokingUser: String?
    private var inFlightDownloads: [CacheKey: Task<URL, Error>] = [:]
    private var inMemoryMetadata: (release: RunnerRelease, checkedAt: Date)?

    init(
        cacheDirectory: URL,
        downloadFile: @escaping RunnerInstaller.FileDownloader,
        invokingUser: String? = ConfigService.invokingUser(
            effectiveUserID: geteuid(),
            environment: ProcessInfo.processInfo.environment
        )
    ) {
        self.cacheDirectory = cacheDirectory
        self.downloadFile = downloadFile
        self.invokingUser = invokingUser
    }

    func cachedArchiveURL(for version: String, platform: RunnerPlatform) -> URL {
        cacheDirectory.appendingPathComponent(platform.assetFilename(version: version), isDirectory: false)
    }

    /// Returns the in-memory resolved release metadata.
    ///
    /// Expected SHA-256 digests are intentionally never persisted to a writable local
    /// sidecar file so local cache tampering cannot forge expected checksums.
    func loadCachedMetadata() -> (release: RunnerRelease, checkedAt: Date)? {
        inMemoryMetadata
    }

    /// Updates in-memory resolved release metadata without ever downgrading an
    /// already-resolved newer release version.
    func saveCachedMetadata(release: RunnerRelease, checkedAt: Date) {
        guard RunnerInstaller.isValidReleaseVersion(release.version),
              let incomingVersion = SemanticVersion(release.version),
              let fallbackVersion = SemanticVersion(RunnerInstaller.fallbackRunnerVersion),
              incomingVersion >= fallbackVersion else {
            return
        }

        if let existing = inMemoryMetadata,
           let existingVersion = SemanticVersion(existing.release.version),
           existingVersion > incomingVersion {
            inMemoryMetadata = (release: existing.release, checkedAt: checkedAt)
            return
        }

        inMemoryMetadata = (release: release, checkedAt: checkedAt)
    }

    /// Returns whether a SHA-256-verified archive for `(release, platform)` already
    /// exists on disk in the cache.
    func hasVerifiedArchive(for release: RunnerRelease, platform: RunnerPlatform) -> Bool {
        guard let expectedSHA256 = release.checksum(for: platform).flatMap(RunnerInstaller.normalizedSHA256) else {
            return false
        }
        let archiveURL = cachedArchiveURL(for: release.version, platform: platform)
        guard let actualSHA256 = try? RunnerInstaller.sha256OfFile(atPath: archiveURL.path) else {
            return false
        }
        return RunnerInstaller.constantTimeEquals(actualSHA256, expectedSHA256)
    }

    /// Returns a verified local archive URL for `(release, platform)`.
    ///
    /// Reuses an existing cached archive when its on-disk SHA-256 matches the
    /// expected digest. Otherwise downloads into a private staging file, verifies
    /// its SHA-256 before moving it atomically into the cache, and fails closed
    /// on any checksum mismatch or missing checksum.
    func verifiedArchive(for release: RunnerRelease, platform: RunnerPlatform) async throws -> URL {
        let assetName = platform.assetFilename(version: release.version)
        guard RunnerInstaller.isValidReleaseVersion(release.version),
              let expectedSHA256 = release.checksum(for: platform).flatMap(RunnerInstaller.normalizedSHA256) else {
            throw InstallerError.missingChecksum(asset: assetName)
        }

        let destinationURL = cachedArchiveURL(for: release.version, platform: platform)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            if let cachedSHA256 = try? RunnerInstaller.sha256OfFile(atPath: destinationURL.path),
               RunnerInstaller.constantTimeEquals(cachedSHA256, expectedSHA256) {
                return destinationURL
            }
            // Cached file is corrupted, symlinked, or tampered with; evict before fetching fresh.
            try? FileManager.default.removeItem(at: destinationURL)
        }

        let key = CacheKey(platform: platform, version: release.version)
        if let existingTask = inFlightDownloads[key] {
            return try await existingTask.value
        }

        guard let sourceURL = URL(string: release.downloadURL(for: platform)) else {
            throw InstallerError.invalidURL
        }

        let cacheDir = cacheDirectory
        let downloader = downloadFile
        let userToRestore = invokingUser
        let task = Task<URL, Error> {
            try Self.ensureCacheDirectory(at: cacheDir)
            let stagingURL = cacheDir.appendingPathComponent(".staging-\(UUID().uuidString).tar.gz", isDirectory: false)
            defer { try? FileManager.default.removeItem(at: stagingURL) }

            try await downloader(sourceURL, stagingURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagingURL.path)

            let actualSHA256: String
            do {
                actualSHA256 = try RunnerInstaller.sha256OfFile(atPath: stagingURL.path)
            } catch {
                throw InstallerError.downloadFailed
            }

            guard RunnerInstaller.constantTimeEquals(actualSHA256, expectedSHA256) else {
                throw InstallerError.checksumMismatch(
                    asset: assetName,
                    expected: expectedSHA256,
                    actual: actualSHA256
                )
            }

            // Atomically publish the verified archive without following symlinks at destination.
            guard Darwin.rename(stagingURL.path, destinationURL.path) == 0 else {
                throw InstallerError.downloadFailed
            }
            Self.restoreOwnershipIfNeeded(at: cacheDir, invokingUser: userToRestore)
            Self.pruneOlderArchives(in: cacheDir, platform: platform, keepingVersion: release.version)
            return destinationURL
        }

        inFlightDownloads[key] = task
        defer { inFlightDownloads.removeValue(forKey: key) }
        return try await task.value
    }

    // MARK: - Private Helpers

    private static func ensureCacheDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private static func pruneOlderArchives(in directory: URL, platform: RunnerPlatform, keepingVersion: String) {
        guard let keepSemver = SemanticVersion(keepingVersion),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        let prefix = "actions-runner-\(platform.rawValue)-"
        let suffix = ".tar.gz"
        for entry in entries where entry.hasPrefix(prefix) && entry.hasSuffix(suffix) {
            let versionStart = entry.index(entry.startIndex, offsetBy: prefix.count)
            let versionEnd = entry.index(entry.endIndex, offsetBy: -suffix.count)
            guard versionStart < versionEnd else { continue }
            let version = String(entry[versionStart..<versionEnd])
            guard let candidateSemver = SemanticVersion(version),
                  candidateSemver < keepSemver else {
                continue
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(entry))
        }
    }

    private static func restoreOwnershipIfNeeded(at directory: URL, invokingUser: String?) {
        guard let invokingUser, UserIsolationService.isValidUsername(invokingUser) else { return }
        let chown = Process()
        chown.executableURL = URL(fileURLWithPath: "/usr/sbin/chown")
        chown.arguments = ["-R", "\(invokingUser):staff", directory.path]
        chown.environment = ProcessExecutor.minimalSystemEnvironment
        chown.standardOutput = FileHandle.nullDevice
        chown.standardError = FileHandle.nullDevice
        try? chown.run()
        chown.waitUntilExit()
    }
}

/// Handles downloading, SHA-256 verification, caching, and installing the GitHub Actions runner binary.
final class RunnerInstaller: @unchecked Sendable {
    typealias ReleaseFetcher = @Sendable (URLRequest) async throws -> (Data, Int)
    typealias FileDownloader = @Sendable (URL, URL) async throws -> Void

    static let shared = RunnerInstaller()

    /// Runner version used when the latest release can't be resolved.
    /// Must stay at or above GitHub's minimum supported runner version, or
    /// newly created runners fail to register.
    static let fallbackRunnerVersion = "2.339.1"

    /// Official SHA-256 digests from the `actions/runner` v2.339.1 release notes and asset digests.
    static let fallbackChecksums: [RunnerPlatform: String] = [
        .osxArm64: "7858ee3f0b31047857e4d2a5ab1858ac57dc585152033cc3c806434376826962",
        .osxX64: "f959dbe3ace5e5a606cddbdd3ea71f0fedaffcb9b65e1d1e12732a4282287c35",
        .linuxArm64: "e281e58381a03c67a5f4387b0323ac57c879e24872a46e14570b1ef0690f49d0",
    ]

    static let fallbackRelease = RunnerRelease(
        version: fallbackRunnerVersion,
        checksums: fallbackChecksums
    )

    static let latestReleaseURL = URL(string: "https://api.github.com/repos/actions/runner/releases/latest")!

    /// How often the menu bar app refreshes the cached runner template in the background.
    static let templateRefreshInterval: TimeInterval = 6 * 60 * 60

    /// Short TTL for reusing resolved release metadata during bulk runner creation.
    static let defaultReleaseMetadataTTL: TimeInterval = 5 * 60

    let cache: RunnerArchiveCache
    private let fetchLatestRelease: ReleaseFetcher
    private let releaseMetadataTTL: TimeInterval
    private let templateRefreshInterval: TimeInterval
    private let now: @Sendable () -> Date

    static func defaultCacheDirectory() -> URL {
        let appSupport = ConfigService.applicationSupportDirectory(
            effectiveUserID: geteuid(),
            environment: ProcessInfo.processInfo.environment,
            fallback: FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
        )
        return appSupport
            .appendingPathComponent("MacRunner", isDirectory: true)
            .appendingPathComponent("runner-cache", isDirectory: true)
    }

    init(
        cacheDirectory: URL = RunnerInstaller.defaultCacheDirectory(),
        releaseMetadataTTL: TimeInterval = RunnerInstaller.defaultReleaseMetadataTTL,
        templateRefreshInterval: TimeInterval = RunnerInstaller.templateRefreshInterval,
        now: @escaping @Sendable () -> Date = Date.init,
        fetchLatestRelease: @escaping ReleaseFetcher = RunnerInstaller.liveFetchRelease,
        downloadFile: @escaping FileDownloader = RunnerInstaller.liveDownloadFile
    ) {
        self.cache = RunnerArchiveCache(
            cacheDirectory: cacheDirectory,
            downloadFile: downloadFile
        )
        self.releaseMetadataTTL = releaseMetadataTTL
        self.templateRefreshInterval = templateRefreshInterval
        self.now = now
        self.fetchLatestRelease = fetchLatestRelease
    }

    // MARK: - Release Resolution & Checksum Parsing

    static func isValidReleaseVersion(_ version: String) -> Bool {
        version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
    }

    static func normalizedSHA256(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 64,
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 0x30 && $0.value <= 0x39) ||
                  ($0.value >= 0x61 && $0.value <= 0x66)
              }) else {
            return nil
        }
        return trimmed
    }

    /// Constant-time comparison over UTF-8 bytes of two digest strings.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    /// Computes lowercase SHA-256 hex of a regular file using `O_NOFOLLOW | O_CLOEXEC`.
    static func sha256OfFile(atPath path: String) throws -> String {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { Darwin.close(fd) }
        return try sha256OfOpenRegularFile(fd: fd)
    }

    private static func sha256OfOpenRegularFile(fd: Int32) throws -> String {
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EINVAL)
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Parses SHA-256 digests for `osx-arm64`, `osx-x64`, and `linux-arm64` from an
    /// `actions/runner` GitHub release body.
    ///
    /// Expected format in GitHub release notes:
    /// `- actions-runner-osx-arm64-2.339.1.tar.gz <!-- BEGIN SHA osx-arm64 --><64-hex><!-- END SHA osx-arm64 -->`
    ///
    /// Fails closed (omits the platform) if markers are duplicated or if a line mentions
    /// a different runner version than `version`.
    static func parseChecksums(fromReleaseBody body: String, version: String? = nil) -> [RunnerPlatform: String] {
        var result: [RunnerPlatform: String] = [:]
        let nsBody = body as NSString
        let fullRange = NSRange(location: 0, length: nsBody.length)

        for platform in RunnerPlatform.allCases {
            let escapedPlatform = NSRegularExpression.escapedPattern(for: platform.rawValue)
            let pattern = #"<!--\s*BEGIN\s+SHA\s+\#(escapedPlatform)\s*-->\s*([0-9a-fA-F]{64})\s*<!--\s*END\s+SHA\s+\#(escapedPlatform)\s*-->"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }

            let matches = regex.matches(in: body, options: [], range: fullRange)
            // Fail closed on duplicate/ambiguous markers for the same platform.
            guard matches.count == 1,
                  let match = matches.first,
                  match.numberOfRanges >= 2 else {
                continue
            }

            if let version {
                let lineRange = nsBody.lineRange(for: match.range)
                let line = nsBody.substring(with: lineRange)
                let assetPrefix = "actions-runner-\(platform.rawValue)-"
                if line.contains(assetPrefix), !line.contains(platform.assetFilename(version: version)) {
                    continue
                }
            }

            let rawDigest = nsBody.substring(with: match.range(at: 1))
            if let normalized = normalizedSHA256(rawDigest) {
                result[platform] = normalized
            }
        }

        return result
    }

    /// Parses version and per-platform SHA-256 checksums from a GitHub Releases API response.
    ///
    /// Cross-checks release-body checksums against GitHub's `assets[].digest` field when both
    /// are present, rejecting the release if they disagree.
    static func release(fromLatestReleaseData data: Data, statusCode: Int) -> RunnerRelease? {
        struct LatestReleasePayload: Decodable {
            struct Asset: Decodable {
                let name: String
                let digest: String?
            }

            let tagName: String
            let body: String?
            let assets: [Asset]?

            enum CodingKeys: String, CodingKey {
                case tagName = "tag_name"
                case body
                case assets
            }
        }

        guard statusCode == 200,
              let payload = try? JSONDecoder().decode(LatestReleasePayload.self, from: data) else {
            return nil
        }

        let tag = payload.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag

        guard isValidReleaseVersion(version),
              let resolved = SemanticVersion(version),
              let fallback = SemanticVersion(fallbackRunnerVersion),
              resolved >= fallback else {
            return nil
        }

        let bodyChecksums = parseChecksums(fromReleaseBody: payload.body ?? "", version: version)

        var assetChecksums: [RunnerPlatform: String] = [:]
        if let assets = payload.assets {
            for platform in RunnerPlatform.allCases {
                let expectedName = platform.assetFilename(version: version)
                let matchingAssets = assets.filter { $0.name == expectedName }
                guard matchingAssets.count == 1,
                      let rawDigest = matchingAssets.first?.digest?.trimmingCharacters(in: .whitespacesAndNewlines),
                      rawDigest.lowercased().hasPrefix("sha256:"),
                      let normalized = normalizedSHA256(String(rawDigest.dropFirst("sha256:".count))) else {
                    continue
                }
                assetChecksums[platform] = normalized
            }
        }

        var merged: [RunnerPlatform: String] = [:]
        for platform in RunnerPlatform.allCases {
            switch (bodyChecksums[platform], assetChecksums[platform]) {
            case let (bodyDigest?, assetDigest?):
                // Fail closed if release notes and GitHub asset digest disagree.
                guard constantTimeEquals(bodyDigest, assetDigest) else {
                    return nil
                }
                merged[platform] = bodyDigest
            case let (bodyDigest?, nil):
                merged[platform] = bodyDigest
            case let (nil, assetDigest?):
                merged[platform] = assetDigest
            case (nil, nil):
                break
            }
        }

        guard !merged.isEmpty else { return nil }
        return RunnerRelease(version: version, checksums: merged)
    }

    /// Resolve the runner version to install: the latest actions/runner release,
    /// or `fallbackRunnerVersion` if the lookup fails or returns something older.
    func resolveRunnerVersion() async -> String {
        await resolveRunnerRelease().version
    }

    /// Resolves the latest `actions/runner` release together with verified SHA-256 checksums.
    ///
    /// Uses short-lived cached metadata so bulk runner creation doesn't hammer the GitHub API.
    /// Falls back to a cached verified release or `fallbackRelease` (which includes pinned
    /// SHA-256 digests) if the lookup fails or omits checksums for the requested platform.
    func resolveRunnerRelease(
        for platform: RunnerPlatform? = RunnerPlatform.currentMacOS,
        forceRefresh: Bool = false
    ) async -> RunnerRelease {
        let currentTime = now()
        let cachedMetadata = await cache.loadCachedMetadata()

        if !forceRefresh,
           let cachedMetadata,
           currentTime.timeIntervalSince(cachedMetadata.checkedAt) < releaseMetadataTTL,
           platform.map({ cachedMetadata.release.checksum(for: $0) != nil }) ?? true {
            return cachedMetadata.release
        }

        var request = URLRequest(url: Self.latestReleaseURL, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("mac-runner", forHTTPHeaderField: "User-Agent")

        do {
            let (data, statusCode) = try await fetchLatestRelease(request)
            if let fetched = Self.release(fromLatestReleaseData: data, statusCode: statusCode),
               platform.map({ fetched.checksum(for: $0) != nil }) ?? true {
                // Never downgrade an already-resolved newer release.
                if let cachedRelease = cachedMetadata?.release,
                   let cachedSemver = SemanticVersion(cachedRelease.version),
                   let fetchedSemver = SemanticVersion(fetched.version),
                   cachedSemver > fetchedSemver,
                   platform.map({ cachedRelease.checksum(for: $0) != nil }) ?? true {
                    await cache.saveCachedMetadata(release: cachedRelease, checkedAt: currentTime)
                    return cachedRelease
                }

                await cache.saveCachedMetadata(release: fetched, checkedAt: currentTime)
                return fetched
            }
            print("Latest actions/runner release metadata was unavailable or missing SHA-256 checksums; falling back to verified release")
        } catch {
            print("Could not resolve latest runner release (\(error.localizedDescription)); falling back to verified release")
        }

        if let cachedRelease = cachedMetadata?.release,
           let platform,
           await cache.hasVerifiedArchive(for: cachedRelease, platform: platform) {
            return cachedRelease
        }

        return Self.fallbackRelease
    }

    /// Legacy version-only parser retained for callers/tests inspecting tag_name parsing.
    static func runnerVersion(fromLatestReleaseData data: Data, statusCode: Int) -> String {
        struct LatestRelease: Decodable {
            let tagName: String

            enum CodingKeys: String, CodingKey {
                case tagName = "tag_name"
            }
        }

        guard statusCode == 200,
              let release = try? JSONDecoder().decode(LatestRelease.self, from: data) else {
            return fallbackRunnerVersion
        }

        let tag = release.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag

        guard isValidReleaseVersion(version),
              let resolved = SemanticVersion(version),
              let fallback = SemanticVersion(fallbackRunnerVersion),
              resolved >= fallback else {
            return fallbackRunnerVersion
        }

        return version
    }

    /// Linux arm64 runner, for container runners on Apple Silicon.
    static func linuxDownloadURL(version: String) -> String {
        RunnerPlatform.linuxArm64.downloadURL(version: version)
    }

    static func downloadURL(version: String, arch: String) -> String {
        "https://github.com/actions/runner/releases/download/v\(version)/actions-runner-osx-\(arch)-\(version).tar.gz"
    }

    /// Shell command that extracts a host-verified tarball passed on stdin inside a
    /// dedicated service user's workspace.
    static func serviceUserExtractCommand(directory: String) -> String {
        func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return """
        cd \(quoted(directory)) || exit 1; \
        /usr/bin/tar -xzf - || exit 1; \
        /bin/chmod 755 config.sh run.sh bin/Runner.Listener
        """
    }

    /// Shell command that downloads, SHA-256-verifies, and extracts the runner, trying each
    /// candidate URL in turn on download failure while failing closed on any checksum mismatch.
    static func serviceUserInstallCommand(
        directory: String,
        candidates: [RunnerDownloadCandidate]
    ) throws -> String {
        guard !candidates.isEmpty else {
            throw InstallerError.downloadFailed
        }

        func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        var normalizedPairs: [String] = []
        for candidate in candidates {
            guard let expectedSHA256 = normalizedSHA256(candidate.sha256) else {
                throw InstallerError.missingChecksum(asset: candidate.url)
            }
            normalizedPairs.append("\(quoted(candidate.url)) \(quoted(expectedSHA256))")
        }

        let attemptBlocks = normalizedPairs.map { pair in
            """
            set -- \(pair); url="$1"; expected_sha="$2"; \
            echo "Downloading runner from: $url"; rm -f runner.tar.gz; \
            if curl -fsSL --retry 2 -o runner.tar.gz "$url"; then \
            actual_sha="$(/usr/bin/shasum -a 256 runner.tar.gz | /usr/bin/awk '{print $1}')"; \
            if [ "$actual_sha" != "$expected_sha" ]; then \
            echo "ERROR: runner archive SHA-256 mismatch (expected $expected_sha, got $actual_sha)" >&2; \
            rm -f runner.tar.gz; exit 1; \
            fi; \
            if /usr/bin/tar -xzf runner.tar.gz; then installed=1; fi; \
            fi
            """
        }.joined(separator: "; if [ -z \"$installed\" ]; then ")

        let closingFi = String(repeating: "; fi", count: max(0, normalizedPairs.count - 1))

        return """
        cd \(quoted(directory)) || exit 1; installed=; \
        \(attemptBlocks)\(closingFi); \
        rm -f runner.tar.gz; test -n "$installed" || exit 1; \
        /bin/chmod 755 config.sh run.sh bin/Runner.Listener
        """
    }

    // MARK: - Scheduled Template Cache Refresh

    /// Refreshes the cached runner tarball under Application Support if due (or forced).
    ///
    /// Only updates the verified tarball template used for future runner installations.
    /// Existing idle/running runners are never touched or downgraded, preserving GitHub's
    /// built-in runner auto-update.
    @discardableResult
    func refreshCachedTemplate(
        for platform: RunnerPlatform? = RunnerPlatform.currentMacOS,
        force: Bool = false
    ) async throws -> RunnerRelease {
        guard let platform else {
            throw InstallerError.unsupportedArchitecture
        }

        let currentTime = now()
        if !force,
           let metadata = await cache.loadCachedMetadata(),
           currentTime.timeIntervalSince(metadata.checkedAt) < templateRefreshInterval,
           await cache.hasVerifiedArchive(for: metadata.release, platform: platform) {
            return metadata.release
        }

        let release = await resolveRunnerRelease(for: platform, forceRefresh: true)
        _ = try await cache.verifiedArchive(for: release, platform: platform)
        return release
    }

    /// Best-effort background refresh for the menu bar automation loop.
    func refreshCachedTemplateIfDue(for platform: RunnerPlatform? = RunnerPlatform.currentMacOS) async {
        do {
            let release = try await refreshCachedTemplate(for: platform, force: false)
            print("Verified cached actions/runner template v\(release.version)")
        } catch {
            print("Runner template cache refresh failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Installation

    /// Download (or reuse verified cache), verify SHA-256, and extract GitHub Actions runner to `directory`.
    func installRunner(to directory: String, isolation: IsolationMode = .none) async throws {
        guard let platform = RunnerPlatform.currentMacOS else {
            throw InstallerError.unsupportedArchitecture
        }

        let release = await resolveRunnerRelease(for: platform)
        try await installRunner(
            release: release,
            platform: platform,
            to: directory,
            isolation: isolation,
            allowFallbackOnDownloadError: release.version != Self.fallbackRunnerVersion
        )
    }

    /// Installs a specific `RunnerRelease` into `directory`, verifying SHA-256 against the
    /// release checksum and failing closed on any checksum mismatch or missing checksum.
    func installRunner(
        release: RunnerRelease,
        platform: RunnerPlatform,
        to directory: String,
        isolation: IsolationMode = .none,
        allowFallbackOnDownloadError: Bool = false
    ) async throws {
        let selectedRelease: RunnerRelease
        let archiveURL: URL

        do {
            archiveURL = try await cache.verifiedArchive(for: release, platform: platform)
            selectedRelease = release
        } catch let error as InstallerError {
            // Never fall back to an older version on checksum tampering or missing checksum.
            switch error {
            case .checksumMismatch, .missingChecksum:
                throw error
            case .downloadFailed where allowFallbackOnDownloadError && release.version != Self.fallbackRunnerVersion:
                archiveURL = try await cache.verifiedArchive(for: Self.fallbackRelease, platform: platform)
                selectedRelease = Self.fallbackRelease
            default:
                throw error
            }
        } catch where allowFallbackOnDownloadError && release.version != Self.fallbackRunnerVersion {
            archiveURL = try await cache.verifiedArchive(for: Self.fallbackRelease, platform: platform)
            selectedRelease = Self.fallbackRelease
        }

        let assetName = platform.assetFilename(version: selectedRelease.version)
        guard let expectedSHA256 = selectedRelease.checksum(for: platform).flatMap(Self.normalizedSHA256) else {
            throw InstallerError.missingChecksum(asset: assetName)
        }

        try extractVerifiedArchive(
            at: archiveURL,
            expectedSHA256: expectedSHA256,
            assetName: assetName,
            to: directory,
            isolation: isolation
        )

        if case .none = isolation {
            try makeExecutable("\(directory)/config.sh")
            try makeExecutable("\(directory)/run.sh")
            try makeExecutable("\(directory)/bin/Runner.Listener")
        }

        print("Runner v\(selectedRelease.version) installed successfully to: \(directory)")
    }

    /// Configure runner with a registration token (caller obtains it via GHCLIService).
    ///
    /// Legacy `repo`-based overload preserved for callers that haven't been
    /// updated to pass an explicit `RunnerTarget`.
    func configureRunner(
        at directory: String,
        repo: String,
        registrationToken: String,
        name: String,
        labels: [String],
        isolation: IsolationMode = .none
    ) async throws {
        try await configureRunner(
            at: directory,
            target: RunnerTarget(scope: .repo, identifier: repo),
            registrationToken: registrationToken,
            name: name,
            labels: labels,
            isolation: isolation
        )
    }

    /// Safely builds a shell command for `./config.sh` with POSIX single-quoting on every argument
    /// so untrusted runner names, labels, URLs, or tokens cannot inject shell commands.
    static func configureRunnerCommand(
        directory: String,
        target: RunnerTarget,
        registrationToken: String,
        name: String,
        labels: [String]
    ) -> String {
        func shellQuote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var args = [
            "./config.sh",
            "--url", target.registrationURL,
            "--token", registrationToken,
            "--name", name,
            "--unattended",
            "--replace"
        ]
        if !labels.isEmpty {
            args.append("--labels")
            args.append(labels.joined(separator: ","))
        }
        let quotedArgs = args.map(shellQuote).joined(separator: " ")
        return "cd \(shellQuote(directory)) && \(quotedArgs)"
    }

    func configureRunner(
        at directory: String,
        target: RunnerTarget,
        registrationToken: String,
        name: String,
        labels: [String],
        isolation: IsolationMode = .none
    ) async throws {
        let configCommand = Self.configureRunnerCommand(
            directory: directory,
            target: target,
            registrationToken: registrationToken,
            name: name,
            labels: labels
        )

        let process: Process
        let pipe = Pipe()

        switch isolation {
        case .none, .container:
            process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", configCommand]
            process.environment = ProcessExecutor.scrubbedEnvironment(from: RunnerEnvironment.environment(enableGUI: false))

        case .dedicatedUser(let username):
            guard UserIsolationService.isValidUsername(username) else {
                throw InstallerError.configurationFailed("Invalid service username")
            }
            // Run config.sh as the service user
            process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = UserIsolationService.sudoShellArguments(
                username: username,
                shell: "/bin/bash",
                command: configCommand
            )
            process.environment = ProcessExecutor.scrubbedEnvironment()
        }

        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        // Read before waiting so config.sh can't block on a full pipe.
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            var output = String(data: outputData, encoding: .utf8) ?? ""
            if !registrationToken.isEmpty {
                output = output.replacingOccurrences(of: registrationToken, with: "[REDACTED]")
            }
            throw InstallerError.configurationFailed(output)
        }

        if isolation == .none || isolation == .container {
            try RunnerEnvironment.writePathSnapshot(
                in: directory,
                environment: RunnerEnvironment.environment(enableGUI: false)
            )
        }

        print("Runner configured successfully")
    }

    /// One-click setup: Download, configure, and register runner.
    ///
    /// Legacy repo-only overload — defaults the runner target to repository scope.
    @discardableResult
    func setupRunner(
        repo: String,
        registrationToken: String,
        name: String,
        labels: [String],
        runnerId: UUID,
        isolation: IsolationMode = .none
    ) async throws -> String {
        try await setupRunner(
            target: RunnerTarget(scope: .repo, identifier: repo),
            registrationToken: registrationToken,
            name: name,
            labels: labels,
            runnerId: runnerId,
            isolation: isolation
        )
    }

    @discardableResult
    func setupRunner(
        target: RunnerTarget,
        registrationToken: String,
        name: String,
        labels: [String],
        runnerId: UUID,
        isolation: IsolationMode = .none
    ) async throws -> String {
        let directory = try RunnerDirectory.path(for: runnerId, isolation: isolation)

        // Install runner binary
        try await installRunner(to: directory, isolation: isolation)

        // When isolated, chown the extracted runner to the service user
        if case .dedicatedUser(let username) = isolation {
            try RunnerDirectory.createDirectoryWithSudo(at: directory, owner: username)
        }

        // Configure with GitHub
        try await configureRunner(
            at: directory,
            target: target,
            registrationToken: registrationToken,
            name: name,
            labels: labels,
            isolation: isolation
        )

        return directory
    }

    // MARK: - Private Helpers

    /// Opens the cached archive with `O_NOFOLLOW`, re-verifies its SHA-256 from that exact
    /// file descriptor (eliminating TOCTOU between verification and extraction), rewinds, and
    /// streams the verified bytes directly to `tar` via stdin.
    private func extractVerifiedArchive(
        at archiveURL: URL,
        expectedSHA256: String,
        assetName: String,
        to directory: String,
        isolation: IsolationMode
    ) throws {
        let fd = Darwin.open(archiveURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw InstallerError.extractionFailed
        }

        let actualSHA256: String
        do {
            actualSHA256 = try Self.sha256OfOpenRegularFile(fd: fd)
        } catch {
            Darwin.close(fd)
            throw InstallerError.extractionFailed
        }

        guard Self.constantTimeEquals(actualSHA256, expectedSHA256) else {
            Darwin.close(fd)
            throw InstallerError.checksumMismatch(
                asset: assetName,
                expected: expectedSHA256,
                actual: actualSHA256
            )
        }

        guard Darwin.lseek(fd, 0, SEEK_SET) == 0 else {
            Darwin.close(fd)
            throw InstallerError.extractionFailed
        }

        let inputHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let outputPipe = Pipe()
        let process = Process()

        switch isolation {
        case .none, .container:
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["-xzf", "-", "-C", directory]
            process.environment = ProcessExecutor.minimalSystemEnvironment

        case .dedicatedUser(let username):
            guard UserIsolationService.isValidUsername(username) else {
                throw InstallerError.extractionFailed
            }
            let command = Self.serviceUserExtractCommand(directory: directory)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = UserIsolationService.sudoShellArguments(
                username: username,
                shell: "/bin/bash",
                command: command
            )
            process.environment = ProcessExecutor.minimalSystemEnvironment
        }

        process.standardInput = inputHandle
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        try process.run()
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let output = String(data: outputData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !output.isEmpty {
                print("Runner archive extraction failed: \(output)")
            }
            throw InstallerError.extractionFailed
        }
    }

    private func makeExecutable(_ path: String) throws {
        let attributes = [FileAttributeKey.posixPermissions: 0o755]
        try FileManager.default.setAttributes(attributes, ofItemAtPath: path)
    }

    private static func liveFetchRelease(request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, statusCode)
    }

    private static func liveDownloadFile(from url: URL, to destination: URL) async throws {
        guard url.scheme?.lowercased() == "https" else {
            throw InstallerError.invalidURL
        }
        print("Downloading runner from: \(url.absoluteString)")
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw InstallerError.downloadFailed
        }

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
    }
}

enum InstallerError: LocalizedError, Equatable, Sendable {
    case unsupportedArchitecture
    case invalidURL
    case downloadFailed
    case missingChecksum(asset: String)
    case checksumMismatch(asset: String, expected: String, actual: String)
    case extractionFailed
    case configurationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture:
            return "Unsupported architecture. Mac Runner requires arm64 or x86_64."
        case .invalidURL:
            return "Invalid download URL"
        case .downloadFailed:
            return "Failed to download runner binary"
        case .missingChecksum(let asset):
            return "Refusing to install \(asset): published SHA-256 checksum is missing or invalid."
        case .checksumMismatch(let asset, let expected, let actual):
            return "Refusing to install \(asset): SHA-256 checksum mismatch (expected \(expected), got \(actual))."
        case .extractionFailed:
            return "Failed to extract runner archive"
        case .configurationFailed(let output):
            return "Failed to configure runner:\n\(output)"
        }
    }
}
