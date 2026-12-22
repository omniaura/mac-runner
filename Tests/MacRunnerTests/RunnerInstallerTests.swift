import XCTest
@testable import MacRunner

private actor CallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(interval)
    }
}

final class RunnerInstallerTests: XCTestCase {
    private func releaseData(tag: String, body: String? = nil, assets: [[String: String]]? = nil) throws -> Data {
        var object: [String: Any] = [
            "tag_name": tag,
            "html_url": "https://github.com/actions/runner/releases/tag/\(tag)"
        ]
        if let body {
            object["body"] = body
        }
        if let assets {
            object["assets"] = assets
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func sampleReleaseBody(
        version: String,
        osxArm64: String,
        osxX64: String,
        linuxArm64: String
    ) -> String {
        """
        ## SHA-256 Checksums

        The SHA-256 checksums for the packages included in this build are shown below:

        - actions-runner-osx-x64-\(version).tar.gz <!-- BEGIN SHA osx-x64 -->\(osxX64)<!-- END SHA osx-x64 -->
        - actions-runner-osx-arm64-\(version).tar.gz <!-- BEGIN SHA osx-arm64 -->\(osxArm64)<!-- END SHA osx-arm64 -->
        - actions-runner-linux-arm64-\(version).tar.gz <!-- BEGIN SHA linux-arm64 -->\(linuxArm64)<!-- END SHA linux-arm64 -->
        """
    }

    private func makeFixtureRunnerArchive(in directory: URL, name: String = "fixture.tar.gz", marker: String = "ok") throws -> (url: URL, sha256: String) {
        let source = directory.appendingPathComponent("src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("bin"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }

        for file in ["config.sh", "run.sh", "bin/Runner.Listener"] {
            try "#!/bin/sh\necho \(marker)\n".write(to: source.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let archive = directory.appendingPathComponent(name)
        let tar = try ProcessExecutor.run("/usr/bin/tar", arguments: ["-czf", archive.path, "-C", source.path, "."])
        XCTAssertTrue(tar.succeeded, tar.output)
        let sha256 = try RunnerInstaller.sha256OfFile(atPath: archive.path)
        return (archive, sha256)
    }

    func testFallbackVersionMeetsGitHubMinimumRunnerVersion() throws {
        let fallback = try XCTUnwrap(SemanticVersion(RunnerInstaller.fallbackRunnerVersion))
        let minimum = try XCTUnwrap(SemanticVersion("2.329.0"))
        XCTAssertGreaterThanOrEqual(fallback, minimum)
    }

    func testFallbackChecksumsAreValidSHA256ForAllPlatforms() {
        for platform in RunnerPlatform.allCases {
            let digest = RunnerInstaller.fallbackChecksums[platform]
            XCTAssertNotNil(digest, "Missing fallback checksum for \(platform.rawValue)")
            XCTAssertEqual(digest.flatMap(RunnerInstaller.normalizedSHA256), digest)
        }
    }

    func testUsesLatestReleaseVersionWhenNewerThanFallback() throws {
        let version = RunnerInstaller.runnerVersion(fromLatestReleaseData: try releaseData(tag: "v9.400.1"), statusCode: 200)
        XCTAssertEqual(version, "9.400.1")
    }

    func testFallsBackWhenLatestReleaseIsOlderThanFallback() throws {
        let version = RunnerInstaller.runnerVersion(fromLatestReleaseData: try releaseData(tag: "v2.311.0"), statusCode: 200)
        XCTAssertEqual(version, RunnerInstaller.fallbackRunnerVersion)
    }

    func testFallsBackOnErrorStatusOrMalformedResponse() throws {
        XCTAssertEqual(
            RunnerInstaller.runnerVersion(fromLatestReleaseData: try releaseData(tag: "v9.0.0"), statusCode: 403),
            RunnerInstaller.fallbackRunnerVersion
        )
        XCTAssertEqual(
            RunnerInstaller.runnerVersion(fromLatestReleaseData: Data("not json".utf8), statusCode: 200),
            RunnerInstaller.fallbackRunnerVersion
        )
        XCTAssertEqual(
            RunnerInstaller.runnerVersion(fromLatestReleaseData: try releaseData(tag: "v9.0.0/../x"), statusCode: 200),
            RunnerInstaller.fallbackRunnerVersion
        )
    }

    func testDownloadURLMatchesActionsRunnerAssetNaming() {
        XCTAssertEqual(
            RunnerInstaller.downloadURL(version: "2.337.0", arch: "arm64"),
            "https://github.com/actions/runner/releases/download/v2.337.0/actions-runner-osx-arm64-2.337.0.tar.gz"
        )
    }

    func testParsesChecksumsFromReleaseBodyForAllSupportedPlatforms() throws {
        let armHash = String(repeating: "a", count: 64)
        let x64Hash = String(repeating: "B", count: 64)
        let linuxHash = String(repeating: "c", count: 64)
        let body = sampleReleaseBody(
            version: "9.400.1",
            osxArm64: armHash,
            osxX64: x64Hash,
            linuxArm64: linuxHash
        )

        let data = try releaseData(tag: "v9.400.1", body: body)
        let parsed = try XCTUnwrap(RunnerInstaller.release(fromLatestReleaseData: data, statusCode: 200))

        XCTAssertEqual(parsed.version, "9.400.1")
        XCTAssertEqual(parsed.checksum(for: .osxArm64), armHash)
        XCTAssertEqual(parsed.checksum(for: .osxX64), x64Hash.lowercased())
        XCTAssertEqual(parsed.checksum(for: .linuxArm64), linuxHash)
    }

    func testRejectsReleaseWhenBodyAndAssetDigestDisagree() throws {
        let armBodyHash = String(repeating: "a", count: 64)
        let armAssetHash = String(repeating: "f", count: 64)
        let x64Hash = String(repeating: "b", count: 64)
        let linuxHash = String(repeating: "c", count: 64)
        let body = sampleReleaseBody(
            version: "9.400.1",
            osxArm64: armBodyHash,
            osxX64: x64Hash,
            linuxArm64: linuxHash
        )
        let assets = [
            [
                "name": "actions-runner-osx-arm64-9.400.1.tar.gz",
                "digest": "sha256:\(armAssetHash)"
            ]
        ]

        let data = try releaseData(tag: "v9.400.1", body: body, assets: assets)
        XCTAssertNil(RunnerInstaller.release(fromLatestReleaseData: data, statusCode: 200))
    }

    func testRejectsDuplicateOrVersionMismatchedBodyChecksums() {
        let hash1 = String(repeating: "1", count: 64)
        let hash2 = String(repeating: "2", count: 64)
        let duplicateBody = """
        - actions-runner-osx-arm64-9.400.1.tar.gz <!-- BEGIN SHA osx-arm64 -->\(hash1)<!-- END SHA osx-arm64 -->
        - actions-runner-osx-arm64-9.400.1.tar.gz <!-- BEGIN SHA osx-arm64 -->\(hash2)<!-- END SHA osx-arm64 -->
        - actions-runner-osx-x64-9.399.0.tar.gz <!-- BEGIN SHA osx-x64 -->\(hash1)<!-- END SHA osx-x64 -->
        - actions-runner-linux-arm64-9.400.1.tar.gz <!-- BEGIN SHA linux-arm64 -->\(hash2)<!-- END SHA linux-arm64 -->
        """

        let parsed = RunnerInstaller.parseChecksums(fromReleaseBody: duplicateBody, version: "9.400.1")
        XCTAssertNil(parsed[.osxArm64], "duplicate SHA markers must fail closed")
        XCTAssertNil(parsed[.osxX64], "mismatched asset version on SHA line must fail closed")
        XCTAssertEqual(parsed[.linuxArm64], hash2)
    }

    func testTamperedTarballFailsInstallationWithClearError() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tamper-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        let targetDir = tempRoot.appendingPathComponent("runner", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let good = try makeFixtureRunnerArchive(in: tempRoot, name: "good.tar.gz", marker: "legit")
        let tampered = try makeFixtureRunnerArchive(in: tempRoot, name: "tampered.tar.gz", marker: "evil")
        XCTAssertNotEqual(good.sha256, tampered.sha256)

        let platform = try XCTUnwrap(RunnerPlatform.currentMacOS)
        let release = RunnerRelease(version: "9.400.1", checksums: [platform: good.sha256])
        let downloadCount = CallCounter()

        let installer = RunnerInstaller(
            cacheDirectory: cacheDir,
            downloadFile: { _, destination in
                await downloadCount.increment()
                try FileManager.default.copyItem(at: tampered.url, to: destination)
            }
        )

        do {
            try await installer.installRunner(
                release: release,
                platform: platform,
                to: targetDir.path,
                isolation: .none,
                allowFallbackOnDownloadError: true
            )
            XCTFail("Expected tampered tarball installation to fail closed")
        } catch let error as InstallerError {
            guard case let .checksumMismatch(asset, expected, actual) = error else {
                return XCTFail("Expected checksumMismatch, got \(error)")
            }
            XCTAssertEqual(asset, platform.assetFilename(version: "9.400.1"))
            XCTAssertEqual(expected, good.sha256)
            XCTAssertEqual(actual, tampered.sha256)
            XCTAssertTrue(error.localizedDescription.contains("SHA-256 checksum mismatch"))
        }

        // Must fail closed without falling back to an older version, caching, or extracting.
        let downloads = await downloadCount.count
        XCTAssertEqual(downloads, 1, "must not silently fall back on checksum mismatch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("run.sh").path))
        let cachedPath = await installer.cache.cachedArchiveURL(for: "9.400.1", platform: platform).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedPath))
    }

    func testMissingChecksumFailsClosedWithoutDownloading() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-sha-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        let targetDir = tempRoot.appendingPathComponent("runner", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let platform = try XCTUnwrap(RunnerPlatform.currentMacOS)
        let downloadCount = CallCounter()
        let installer = RunnerInstaller(
            cacheDirectory: cacheDir,
            downloadFile: { _, _ in
                await downloadCount.increment()
            }
        )

        let releaseWithoutChecksum = RunnerRelease(version: "9.400.1", checksums: [:])
        do {
            try await installer.installRunner(
                release: releaseWithoutChecksum,
                platform: platform,
                to: targetDir.path,
                isolation: .none,
                allowFallbackOnDownloadError: true
            )
            XCTFail("Expected missing checksum to fail closed")
        } catch let error as InstallerError {
            guard case .missingChecksum = error else {
                return XCTFail("Expected missingChecksum, got \(error)")
            }
        }

        let downloads = await downloadCount.count
        XCTAssertEqual(downloads, 0, "must never download when checksum is missing")
    }

    func testCreatingFiveRunnersDownloadsTarballOnce() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("bulk-five-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try makeFixtureRunnerArchive(in: tempRoot, name: "runner.tar.gz", marker: "v9.400.1")
        let body = sampleReleaseBody(
            version: "9.400.1",
            osxArm64: fixture.sha256,
            osxX64: fixture.sha256,
            linuxArm64: fixture.sha256
        )
        let payload = try releaseData(tag: "v9.400.1", body: body)

        let apiCount = CallCounter()
        let downloadCount = CallCounter()
        let installer = RunnerInstaller(
            cacheDirectory: cacheDir,
            fetchLatestRelease: { _ in
                await apiCount.increment()
                return (payload, 200)
            },
            downloadFile: { _, destination in
                await downloadCount.increment()
                try FileManager.default.copyItem(at: fixture.url, to: destination)
            }
        )

        for i in 1...5 {
            let runnerDir = tempRoot.appendingPathComponent("runner-\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: runnerDir, withIntermediateDirectories: true)
            try await installer.installRunner(to: runnerDir.path, isolation: .none)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: runnerDir.appendingPathComponent("config.sh").path))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: runnerDir.appendingPathComponent("run.sh").path))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: runnerDir.appendingPathComponent("bin/Runner.Listener").path))
        }

        let totalDownloads = await downloadCount.count
        let totalAPICalls = await apiCount.count
        XCTAssertEqual(totalDownloads, 1, "creating 5 runners must download the tarball only once")
        XCTAssertEqual(totalAPICalls, 1, "bulk creation should reuse short-lived release metadata")
    }

    func testConcurrentFiveRunnerInstallsShareSingleInFlightDownload() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("concurrent-five-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try makeFixtureRunnerArchive(in: tempRoot, name: "runner.tar.gz", marker: "concurrent")
        let platform = try XCTUnwrap(RunnerPlatform.currentMacOS)
        let release = RunnerRelease(version: "9.400.2", checksums: [platform: fixture.sha256])

        let downloadCount = CallCounter()
        let installer = RunnerInstaller(
            cacheDirectory: cacheDir,
            downloadFile: { _, destination in
                await downloadCount.increment()
                try await Task.sleep(for: .milliseconds(80))
                try FileManager.default.copyItem(at: fixture.url, to: destination)
            }
        )

        var dirs: [URL] = []
        for i in 1...5 {
            let dir = tempRoot.appendingPathComponent("c-runner-\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            dirs.append(dir)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for dir in dirs {
                group.addTask {
                    try await installer.installRunner(release: release, platform: platform, to: dir.path, isolation: .none)
                }
            }
            try await group.waitForAll()
        }

        let totalDownloads = await downloadCount.count
        XCTAssertEqual(totalDownloads, 1, "5 concurrent installs must coalesce into a single download")
        for dir in dirs {
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: dir.appendingPathComponent("bin/Runner.Listener").path))
        }
    }

    func testTamperedCachedTarballIsEvictedAndNeverExtracted() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-cache-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        let runner1 = tempRoot.appendingPathComponent("runner-1", isDirectory: true)
        let runner2 = tempRoot.appendingPathComponent("runner-2", isDirectory: true)
        try FileManager.default.createDirectory(at: runner1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runner2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try makeFixtureRunnerArchive(in: tempRoot, name: "runner.tar.gz", marker: "clean")
        let platform = try XCTUnwrap(RunnerPlatform.currentMacOS)
        let release = RunnerRelease(version: "9.400.3", checksums: [platform: fixture.sha256])

        let downloadCount = CallCounter()
        let installer = RunnerInstaller(
            cacheDirectory: cacheDir,
            downloadFile: { _, destination in
                await downloadCount.increment()
                try FileManager.default.copyItem(at: fixture.url, to: destination)
            }
        )

        // First install populates cache.
        try await installer.installRunner(release: release, platform: platform, to: runner1.path, isolation: .none)
        let cachedURL = await installer.cache.cachedArchiveURL(for: "9.400.3", platform: platform)

        // Corrupt the cached tarball on disk.
        try Data("tampered cached bytes".utf8).write(to: cachedURL)

        // Second install must detect the corrupted cache entry, evict it, re-download, and verify cleanly.
        try await installer.installRunner(release: release, platform: platform, to: runner2.path, isolation: .none)
        let totalDownloads = await downloadCount.count
        XCTAssertEqual(totalDownloads, 2)
        XCTAssertEqual(try RunnerInstaller.sha256OfFile(atPath: cachedURL.path), fixture.sha256)
    }

    func testScheduledTemplateRefreshUpdatesWhenDueAndNeverDowngrades() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("template-refresh-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let v1Fixture = try makeFixtureRunnerArchive(in: tempRoot, name: "v1.tar.gz", marker: "9.400.0")
        let v2Fixture = try makeFixtureRunnerArchive(in: tempRoot, name: "v2.tar.gz", marker: "9.401.0")
        let platform = try XCTUnwrap(RunnerPlatform.currentMacOS)

        let v1Payload = try releaseData(
            tag: "v9.400.0",
            body: sampleReleaseBody(version: "9.400.0", osxArm64: v1Fixture.sha256, osxX64: v1Fixture.sha256, linuxArm64: v1Fixture.sha256)
        )
        let v2Payload = try releaseData(
            tag: "v9.401.0",
            body: sampleReleaseBody(version: "9.401.0", osxArm64: v2Fixture.sha256, osxX64: v2Fixture.sha256, linuxArm64: v2Fixture.sha256)
        )

        final class MockReleaseState: @unchecked Sendable {
            private let lock = NSLock()
            var payload: Data
            init(_ payload: Data) { self.payload = payload }
            func get() -> Data { lock.lock(); defer { lock.unlock() }; return payload }
            func set(_ newPayload: Data) { lock.lock(); defer { lock.unlock() }; payload = newPayload }
        }

        let state = MockReleaseState(v1Payload)
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetchCount = CallCounter()
        let downloadCount = CallCounter()

        let installer = RunnerInstaller(
            cacheDirectory: cacheDir,
            templateRefreshInterval: 6 * 60 * 60,
            now: { clock.now() },
            fetchLatestRelease: { _ in
                await fetchCount.increment()
                return (state.get(), 200)
            },
            downloadFile: { url, destination in
                await downloadCount.increment()
                let src = url.absoluteString.contains("9.401.0") ? v2Fixture.url : v1Fixture.url
                try FileManager.default.copyItem(at: src, to: destination)
            }
        )

        // Initial refresh caches v9.400.0.
        let first = try await installer.refreshCachedTemplate(for: platform, force: false)
        XCTAssertEqual(first.version, "9.400.0")
        let fetch1 = await fetchCount.count
        let dl1 = await downloadCount.count
        XCTAssertEqual(fetch1, 1)
        XCTAssertEqual(dl1, 1)

        // Before 6 hours elapse, scheduled check is a no-op.
        clock.advance(by: 3 * 60 * 60)
        state.set(v2Payload)
        let skipped = try await installer.refreshCachedTemplate(for: platform, force: false)
        XCTAssertEqual(skipped.version, "9.400.0")
        let fetch2 = await fetchCount.count
        XCTAssertEqual(fetch2, 1)

        // After 6 hours elapse, scheduled check picks up v9.401.0 and prunes v9.400.0.
        clock.advance(by: 4 * 60 * 60)
        let updated = try await installer.refreshCachedTemplate(for: platform, force: false)
        XCTAssertEqual(updated.version, "9.401.0")
        let v1CachePath = await installer.cache.cachedArchiveURL(for: "9.400.0", platform: platform).path
        let v2CachePath = await installer.cache.cachedArchiveURL(for: "9.401.0", platform: platform).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1CachePath), "older cached tarball should be pruned")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v2CachePath))

        // If the API ever serves an older version, the cached template must NEVER downgrade.
        state.set(v1Payload)
        let preserved = try await installer.refreshCachedTemplate(for: platform, force: true)
        XCTAssertEqual(preserved.version, "9.401.0")
    }

    func testServiceUserShellSetsTargetUsersHome() {
        let arguments = UserIsolationService.sudoShellArguments(
            username: "_macrunner",
            shell: "/bin/zsh",
            command: "echo $HOME"
        )

        XCTAssertEqual(arguments, ["-n", "-H", "-u", "_macrunner", "/bin/zsh", "-l", "-c", "echo $HOME"])
    }

    func testFallbackFreshnessScriptWarnsAndFailsWhenStale() throws {
        let scriptPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/check-fallback-runner-version.sh")
            .path
        let installerPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Services/RunnerInstaller.swift")
            .path

        guard FileManager.default.fileExists(atPath: scriptPath) else {
            return XCTFail("Expected script at \(scriptPath)")
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-ci-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fallback = try XCTUnwrap(SemanticVersion(RunnerInstaller.fallbackRunnerVersion))
        let major = fallback.components[0]
        let minor = fallback.components[1]

        func runCheck(latestTag: String, body: String = "") throws -> (status: Int32, output: String) {
            let jsonFile = tempRoot.appendingPathComponent("latest-\(UUID().uuidString).json")
            let data = try releaseData(tag: latestTag, body: body)
            try data.write(to: jsonFile)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [scriptPath]
            process.environment = [
                "PATH": "/usr/bin:/bin",
                "INSTALLER_FILE": installerPath,
                "LATEST_RELEASE_JSON": jsonFile.path,
                "MAX_MINOR_BEHIND": "5",
                "WARN_MINOR_BEHIND": "2"
            ]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (process.terminationStatus, output)
        }

        // Current version with matching official checksums passes.
        let currentBody = sampleReleaseBody(
            version: RunnerInstaller.fallbackRunnerVersion,
            osxArm64: try XCTUnwrap(RunnerInstaller.fallbackChecksums[.osxArm64]),
            osxX64: try XCTUnwrap(RunnerInstaller.fallbackChecksums[.osxX64]),
            linuxArm64: try XCTUnwrap(RunnerInstaller.fallbackChecksums[.linuxArm64])
        )
        let fresh = try runCheck(latestTag: "v\(RunnerInstaller.fallbackRunnerVersion)", body: currentBody)
        XCTAssertEqual(fresh.status, 0, fresh.output)

        // 3 minor versions behind emits a warning and exits 0.
        let warning = try runCheck(latestTag: "v\(major).\(minor + 3).0")
        XCTAssertEqual(warning.status, 0, warning.output)
        XCTAssertTrue(warning.output.contains("::warning::"), warning.output)

        // 6 minor versions behind exceeds threshold and fails CI.
        let stale = try runCheck(latestTag: "v\(major).\(minor + 6).0")
        XCTAssertNotEqual(stale.status, 0, stale.output)
        XCTAssertTrue(stale.output.contains("::error::"), stale.output)
    }
}

final class ServiceUserInstallCommandTests: XCTestCase {
    func testDownloadsVerifiesAndExtractsRunnerAsServiceUser() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("installer-\(UUID().uuidString)", isDirectory: true)
        let source = directory.appendingPathComponent("source", isDirectory: true)
        let target = directory.appendingPathComponent("it's target", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for file in ["config.sh", "run.sh", "bin/Runner.Listener"] {
            try "#!/bin/sh\n".write(to: source.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let archive = directory.appendingPathComponent("runner.tar.gz")
        let tar = try ProcessExecutor.run("/usr/bin/tar", arguments: ["-czf", archive.path, "-C", source.path, "."])
        XCTAssertTrue(tar.succeeded, tar.output)
        let archiveSHA = try RunnerInstaller.sha256OfFile(atPath: archive.path)

        let command = try RunnerInstaller.serviceUserInstallCommand(
            directory: target.path,
            candidates: [
                RunnerDownloadCandidate(url: "file:///nonexistent/runner.tar.gz", sha256: String(repeating: "0", count: 64)),
                RunnerDownloadCandidate(url: archive.absoluteString, sha256: archiveSHA)
            ]
        )
        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", command])

        XCTAssertTrue(result.succeeded, result.output)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: target.appendingPathComponent("bin/Runner.Listener").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("runner.tar.gz").path))
    }

    func testFailsWhenNoURLDownloads() throws {
        let command = try RunnerInstaller.serviceUserInstallCommand(
            directory: FileManager.default.temporaryDirectory.path,
            candidates: [
                RunnerDownloadCandidate(url: "file:///nonexistent/runner.tar.gz", sha256: String(repeating: "a", count: 64))
            ]
        )
        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", command])
        XCTAssertFalse(result.succeeded)
    }

    func testServiceUserExtractCommandExtractsFromStdin() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("extract-stdin-\(UUID().uuidString)", isDirectory: true)
        let source = directory.appendingPathComponent("source", isDirectory: true)
        let target = directory.appendingPathComponent("it's target", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for file in ["config.sh", "run.sh", "bin/Runner.Listener"] {
            try "#!/bin/sh\n".write(to: source.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let archive = directory.appendingPathComponent("runner.tar.gz")
        XCTAssertTrue(try ProcessExecutor.run("/usr/bin/tar", arguments: ["-czf", archive.path, "-C", source.path, "."]).succeeded)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", RunnerInstaller.serviceUserExtractCommand(directory: target.path)]
        process.standardInput = try FileHandle(forReadingFrom: archive)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: target.appendingPathComponent("bin/Runner.Listener").path))
    }
}

final class ServiceUserLaunchCommandTests: XCTestCase {
    func testHeadlessEnvironmentWrapsRunnerNotCd() throws {
        let command = UserIsolationService.launchCommand(directory: "/tmp", executable: "/usr/bin/env", enableGUI: false)
        XCTAssertTrue(command.hasPrefix("cd '/tmp' && env "))

        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", command])
        XCTAssertTrue(result.output.contains("CI=true"), result.output)
        XCTAssertTrue(result.output.contains("HEADLESS=true"), result.output)
    }

    func testGUIModeLeavesEnvironmentAlone() {
        XCTAssertEqual(
            UserIsolationService.launchCommand(directory: "/it's", executable: "/run.sh", enableGUI: true),
            "cd '/it'\\''s' && '/run.sh'"
        )
    }
}

final class ProcessTreeKillTests: XCTestCase {
    func testKillCommandSignalsEveryPidAndIgnoresFailures() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()

        // 1 is launchd: not signallable, which must not stop the remaining kills.
        let command = ProcessUtils.killCommand(for: [1, sleeper.processIdentifier])
        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", command])
        sleeper.waitUntilExit()

        XCTAssertTrue(result.succeeded, result.output)
        XCTAssertEqual(sleeper.terminationReason, .uncaughtSignal)
        XCTAssertEqual(sleeper.terminationStatus, SIGTERM)
    }
}

final class ServiceUserInstallFallbackTests: XCTestCase {
    func testTamperedArchiveFailsClosedWithoutFallingThroughToNextURL() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("installer-\(UUID().uuidString)", isDirectory: true)
        let source = directory.appendingPathComponent("source", isDirectory: true)
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for file in ["config.sh", "run.sh", "bin/Runner.Listener"] {
            try "#!/bin/sh\n".write(to: source.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let tampered = directory.appendingPathComponent("tampered.tar.gz")
        try Data("not a valid tarball".utf8).write(to: tampered)
        let good = directory.appendingPathComponent("good.tar.gz")
        XCTAssertTrue(try ProcessExecutor.run("/usr/bin/tar", arguments: ["-czf", good.path, "-C", source.path, "."]).succeeded)
        let goodSHA = try RunnerInstaller.sha256OfFile(atPath: good.path)

        let command = try RunnerInstaller.serviceUserInstallCommand(
            directory: target.path,
            candidates: [
                RunnerDownloadCandidate(url: tampered.absoluteString, sha256: goodSHA),
                RunnerDownloadCandidate(url: good.absoluteString, sha256: goodSHA)
            ]
        )
        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", command])

        XCTAssertFalse(result.succeeded, "tampered download must fail closed")
        XCTAssertTrue(result.output.contains("SHA-256 mismatch"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("bin/Runner.Listener").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("runner.tar.gz").path))
    }
}

final class ServiceUserLogCommandTests: XCTestCase {
    func testLogIsWritableOnlyByOwnerAndNamedWriter() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("runner.log").path

        let command = ProcessManager.serviceUserLogCommand(logFile: log, writer: NSUserName())
        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", command + " && ls -le " + "'\(log)'"])

        XCTAssertTrue(result.succeeded, result.output)
        XCTAssertTrue(
            result.output.contains("-rw-r--r--+") || result.output.contains("-rw-r--r--@"),
            result.output
        )
        XCTAssertTrue(result.output.contains("user:\(NSUserName()) allow write,append"), result.output)
    }
}
