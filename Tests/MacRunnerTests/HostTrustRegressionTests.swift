import Darwin
import Foundation
import XCTest
@testable import MacRunner

/// Regression tests for host-side trust: sudoers scope, root file operations in directories CI jobs
/// can write to, boot-policy attestation, and what `mac-runner worker` claims and exposes.
final class HostTrustRegressionTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-host-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Sudoers

    func testSudoersEntryGrantsOnlyTheServiceUser() throws {
        let entry = try UserIsolationService.sudoersEntry(mainUsername: "alice", serviceUsername: "_macrunner")
        let rules = entry.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
        XCTAssertEqual(rules, [
            "alice ALL=(_macrunner) NOPASSWD: /bin/bash -l -c *",
            "alice ALL=(_macrunner) NOPASSWD: /bin/zsh -l -c *"
        ])

        let file = tempDir.appendingPathComponent("sudoers")
        try entry.write(to: file, atomically: true, encoding: .utf8)
        let check = try ProcessExecutor.run("/usr/sbin/visudo", arguments: ["-cf", file.path])
        XCTAssertTrue(check.succeeded, check.output)

        for (main, service) in [("root", "_macrunner"), ("alice", "root"), ("a\nb", "_macrunner"), ("alice", "x ALL")] {
            XCTAssertThrowsError(try UserIsolationService.sudoersEntry(mainUsername: main, serviceUsername: service))
        }
    }

    func testLegacyRootSudoersRulesAreDetected() {
        XCTAssertTrue(UserIsolationService.listsLegacyRootRules("""
        User alice may run the following commands on mac:
            (ALL) ALL
            (_macrunner) NOPASSWD: /bin/bash -l -c *
            (root) NOPASSWD: /usr/sbin/chown -R _macrunner\\:staff /Users/_macrunner/*
        """))
        XCTAssertFalse(UserIsolationService.listsLegacyRootRules("""
        User alice may run the following commands on mac:
            (ALL) ALL
            (_macrunner) NOPASSWD: /bin/bash -l -c *
            (root) NOPASSWD: /usr/bin/dscl
        """))
        XCTAssertEqual(UserIsolationService.sudoListArguments(invokingUser: nil), ["-n", "-l"])
        XCTAssertEqual(UserIsolationService.sudoListArguments(invokingUser: "alice"), ["-n", "-l", "-U", "alice"])
    }

    // MARK: - Root file operations

    func testRunnerDirectoriesAreCreatedAsTheServiceUser() throws {
        let arguments = try RunnerDirectory.createDirectoryArguments(at: "/Users/_macrunner/.mac-runner/it's", owner: "_macrunner")
        XCTAssertEqual(Array(arguments.prefix(7)), ["-n", "-H", "-u", "_macrunner", "/bin/bash", "-l", "-c"])
        XCTAssertFalse(arguments.joined(separator: " ").contains("chown"))

        // Run the generated command (without sudo) to prove the quoting holds.
        let path = tempDir.appendingPathComponent("it's $(touch pwned)").path
        let command = try XCTUnwrap(RunnerDirectory.createDirectoryArguments(at: path, owner: "_macrunner").last)
        XCTAssertTrue(try ProcessExecutor.run("/bin/bash", arguments: ["-c", command]).succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        for (bad, owner) in [("relative", "_macrunner"), ("/a/../etc", "_macrunner"), ("/a\0b", "_macrunner"), ("/a", "root")] {
            XCTAssertThrowsError(try RunnerDirectory.createDirectoryArguments(at: bad, owner: owner))
        }
    }

    func testHomePopulationReplacesPlantedProfileLinkInsteadOfFollowingIt() throws {
        let victim = tempDir.appendingPathComponent("victim")
        try "original".write(to: victim, atomically: true, encoding: .utf8)
        let home = tempDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".zprofile"), withDestinationURL: victim)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", UserIsolationService.populateHomeCommand(homePath: home.path)]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data("export A=1\n".utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".zprofile"), encoding: .utf8), "export A=1\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".mac-runner/runners").path))
    }

    func testHomePopulationMovesUnwritableDirectoriesAside() throws {
        for unwritable in [".mac-runner", ".mac-runner/runners"] {
            let home = tempDir.appendingPathComponent("home-\(unwritable.count)", isDirectory: true)
            let runners = home.appendingPathComponent(".mac-runner/runners", isDirectory: true)
            try FileManager.default.createDirectory(at: runners, withIntermediateDirectories: true)
            try "keep".write(to: runners.appendingPathComponent("data"), atomically: true, encoding: .utf8)
            let locked = home.appendingPathComponent(unwritable)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)

            let command = UserIsolationService.populateHomeCommand(homePath: home.path)
            let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", "{ \(command); } </dev/null"])
            XCTAssertTrue(result.succeeded, result.output)
            XCTAssertTrue(FileManager.default.isWritableFile(atPath: runners.path))
            let siblings = try FileManager.default.contentsOfDirectory(atPath: locked.deletingLastPathComponent().path)
            let moved = try XCTUnwrap(siblings.first { $0.hasPrefix(locked.lastPathComponent + ".unwritable.") })
            let movedURL = locked.deletingLastPathComponent().appendingPathComponent(moved)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: movedURL.path)
            let kept = try FileManager.default.subpathsOfDirectory(atPath: movedURL.path)
            XCTAssertTrue(kept.contains { $0.hasSuffix("data") }, "Existing files must survive")
        }
    }

    func testHomePopulationReplacesTempDirectoryLinkedElsewhere() throws {
        let home = tempDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let tmp = home.appendingPathComponent(".tmp")
        try FileManager.default.createSymbolicLink(atPath: tmp.path, withDestinationPath: "/tmp")

        try "custom".write(to: home.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)

        let command = UserIsolationService.populateHomeCommand(homePath: home.path, keepsExistingProfile: true)
        let result = try ProcessExecutor.run("/bin/bash", arguments: ["-c", "{ \(command); } </dev/null"])
        XCTAssertTrue(result.succeeded, result.output)
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".zprofile"), encoding: .utf8), "custom")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".zprofile.new").path))
        let attributes = try FileManager.default.attributesOfItem(atPath: tmp.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
    }

    /// Uses a supplementary group instead of another user, so the real `fchown` path runs without root.
    func testOwnershipRepairSkipsHardLinksAndSymlinks() throws {
        let outside = tempDir.appendingPathComponent("outside")
        try "secret".write(to: outside, atomically: true, encoding: .utf8)
        let originalGroup = try groupID(outside)
        let target = try otherGroup(than: originalGroup)

        let tree = tempDir.appendingPathComponent("tree", isDirectory: true)
        let nested = tree.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let ordinary = nested.appendingPathComponent("ordinary")
        try "mine".write(to: ordinary, atomically: true, encoding: .utf8)
        let hardLink = nested.appendingPathComponent("hard-link")
        try FileManager.default.linkItem(at: outside, to: hardLink)
        let symlink = nested.appendingPathComponent("symlink")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)

        let skipped = SafeOwnership.restore(at: tree.path, uid: getuid(), gid: target)
        XCTAssertEqual(Set(skipped), [hardLink.path, symlink.path])
        XCTAssertEqual(try groupID(outside), originalGroup, "A linked file outside the tree must keep its owner")
        for url in [tree, nested, ordinary] { XCTAssertEqual(try groupID(url), target, url.lastPathComponent) }

        let rootLink = tempDir.appendingPathComponent("tree-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: tree)
        XCTAssertEqual(SafeOwnership.restore(at: rootLink.path, uid: getuid(), gid: originalGroup), [rootLink.path])
        XCTAssertEqual(try groupID(tree), target)
    }

    /// Unlinking the planted name after it is opened would leave the outside file with one link.
    func testOwnershipRepairWinsRaceAgainstUnlinkedHardLink() throws {
        let outside = tempDir.appendingPathComponent("outside")
        try "secret".write(to: outside, atomically: true, encoding: .utf8)
        let originalGroup = try groupID(outside)
        let tree = tempDir.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tree, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o750]
        )
        let hardLink = tree.appendingPathComponent("hard-link")
        try FileManager.default.linkItem(at: outside, to: hardLink)

        var attempts = 0
        let skipped = SafeOwnership.restore(at: tree.path, uid: getuid(), gid: try otherGroup(than: originalGroup)) { path in
            attempts += 1
            XCTAssertNotEqual(unlink(path), 0, "The directory must be locked while its files are checked")
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(skipped, [hardLink.path])
        XCTAssertEqual(try groupID(outside), originalGroup)
        let mode = try FileManager.default.attributesOfItem(atPath: tree.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o750, "The original mode must come back")
    }

    func testOwnershipRepairRefusesDirectoriesWithACLs() throws {
        let tree = tempDir.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let file = tree.appendingPathComponent("file")
        try "mine".write(to: file, atomically: true, encoding: .utf8)
        let originalGroup = try groupID(file)
        let acl = try ProcessExecutor.run("/bin/chmod", arguments: ["+a", "everyone allow delete_child,add_file", tree.path])
        XCTAssertTrue(acl.succeeded, acl.output)

        let skipped = SafeOwnership.restore(at: tree.path, uid: getuid(), gid: try otherGroup(than: originalGroup))
        XCTAssertEqual(skipped, [file.path])
        XCTAssertEqual(try groupID(file), originalGroup)

        // The entry macOS itself puts on ~/Library must not block repair.
        for arguments in [["-N", tree.path], ["+a", "everyone deny delete", tree.path]] {
            XCTAssertTrue(try ProcessExecutor.run("/bin/chmod", arguments: arguments).succeeded)
        }
        let target = try otherGroup(than: originalGroup)
        XCTAssertEqual(SafeOwnership.restore(at: tree.path, uid: getuid(), gid: target), [])
        XCTAssertEqual(try groupID(file), target)
    }

    func testOwnershipRepairBoundsDepth() throws {
        var deepest = tempDir.appendingPathComponent("tree", isDirectory: true)
        let tree = deepest
        for _ in 0..<(SafeOwnership.maxDepth + 5) { deepest.appendPathComponent("d", isDirectory: true) }
        try FileManager.default.createDirectory(at: deepest, withIntermediateDirectories: true)

        let skipped = SafeOwnership.restore(at: tree.path, uid: getuid(), gid: try groupID(tree))
        XCTAssertEqual(skipped.count, 1)
        XCTAssertEqual(skipped.first?.hasSuffix(String(repeating: "/d", count: SafeOwnership.maxDepth)), true)
    }

    func testConfigOwnershipFailureIsReported() {
        let required = ["/c", "/c/config.json"]
        XCTAssertNoThrow(try ConfigService.requireRestored(required, skipped: ["/c/unrelated-link"]))
        XCTAssertThrowsError(try ConfigService.requireRestored(required, skipped: ["/c/config.json"]))
        XCTAssertThrowsError(try ConfigService.requireRestored(required, skipped: ["/c"]))
    }

    private func otherGroup(than original: gid_t) throws -> gid_t {
        var groups = [gid_t](repeating: 0, count: Int(NGROUPS_MAX))
        let count = getgroups(Int32(groups.count), &groups)
        return try XCTUnwrap(groups.prefix(Int(max(0, count))).first { $0 != original })
    }

    // MARK: - Boot policy

    func testLocalPolicyFlagsDecideBootSecurity() {
        let nonce = ["lp-lpnh": Data([0x7d, 0x21])]
        func evaluate(_ flags: [String: Data]) -> BootSecurityPolicy? {
            HostSecurityVerifier.evaluateLocalPolicy(nonce.merging(flags) { $1 })
        }
        XCTAssertEqual(evaluate([:]), .fullSecurity)
        XCTAssertEqual(evaluate(["lp-smb0": Data([0])]), .fullSecurity)
        XCTAssertEqual(evaluate(["lp-smb0": Data([1])]), .reducedSecurity)
        XCTAssertEqual(evaluate(["lp-smb0": Data([1]), "lp-smb2": Data([1])]), .reducedSecurity)
        XCTAssertEqual(evaluate(["lp-smb0": Data([1]), "lp-smb1": Data([1])]), .permissiveSecurity)
        // Production chip properties say nothing about the LocalPolicy.
        XCTAssertNil(HostSecurityVerifier.evaluateLocalPolicy(["effective-security-mode-ap": Data([1, 0, 0, 0])]))
    }

    func testBputilOutputParsing() {
        func output(_ mode: String, kexts: String) -> String {
            """
            Security Mode:               \(mode)
            3rd Party Kexts Status:      \(kexts)
            User-allowed MDM Control:    Enabled    (smb3): 1
            """
        }
        let noKexts = "Disabled   (smb2): absent"
        XCTAssertEqual(HostSecurityVerifier.parseBputilOutput(output("Full       (smb0): absent", kexts: noKexts)), .fullSecurity)
        XCTAssertEqual(HostSecurityVerifier.parseBputilOutput(output("Reduced    (smb0): 1", kexts: noKexts)), .reducedSecurity)
        XCTAssertEqual(HostSecurityVerifier.parseBputilOutput(output("Permissive (smb0 && smb1): 1", kexts: noKexts)), .permissiveSecurity)
        XCTAssertEqual(
            HostSecurityVerifier.parseBputilOutput(output("Full       (smb0): absent", kexts: "Enabled    (smb2): 1")),
            .reducedSecurity
        )
        // Full Security needs an explicit "Disabled" line, not merely the absence of "Enabled".
        XCTAssertEqual(HostSecurityVerifier.parseBputilOutput("Security Mode: Full (smb0): absent"), .unreadable)
        XCTAssertEqual(HostSecurityVerifier.parseBputilOutput("This tool requires running as root"), .unreadable)
    }

    func testBootSecurityIsNeverClaimedFromChipProperties() {
        let (policy, source) = HostSecurityVerifier.checkBootSecurityPolicy()
        if policy == .fullSecurity {
            XCTAssertTrue(["IODeviceTree:/chosen/asmb", "bputil"].contains(source), source)
        }
        XCTAssertTrue(Tier2VerificationPolicy.publicPoolTier2.requireVerifiedFullBootSecurity)
    }

    // MARK: - Worker claims and storage

    func testSandboxedWorkspaceWorkerNeverClaimsVMIsolation() async throws {
        let posture = try await makeDaemon(driver: .sandboxedWorkspace).collectLivePosture()
        XCTAssertFalse(posture.vmLockdownCompliant)
        XCTAssertFalse(posture.userspaceNetworkIsolated)
        XCTAssertFalse(posture.egressRelayEnforced)
        XCTAssertFalse(posture.tier2Eligible)
        XCTAssertTrue(posture.blockingReasons.contains("vm-tier2-lockdown-not-enforced"))

        let virtualized = try await makeDaemon(driver: .virtualization).collectLivePosture()
        XCTAssertTrue(virtualized.vmLockdownCompliant)
        XCTAssertTrue(virtualized.userspaceNetworkIsolated)
        XCTAssertTrue(virtualized.egressRelayEnforced)
    }

    func testIdentityKeyDirectoryIsOutsideLeaseRoot() {
        XCTAssertEqual(
            WorkerDaemon.defaultAttestationDirectory(leaseRoot: "/var/lib/ditto/leases/").path,
            "/var/lib/ditto/leases-attestation"
        )
    }

    func testExecIsRefusedWhenWorkerIsAlreadySandboxed() async throws {
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: tempDir.appendingPathComponent("nested").path,
            isWorkerSandboxed: { true }
        )
        let outcome = await executor.execute(job: MacComputeJobView(
            id: "exec",
            leaseId: "lease-a",
            nodeId: "node-1",
            kind: "exec",
            state: "claimed",
            payload: .object(["argv": .array([.string("/bin/echo"), .string("ran")])])
        ))
        XCTAssertEqual(outcome.status, "failed")
        XCTAssertNil(outcome.result)
    }

    func testWorkerDeletesIdentityKeyLeftInLeaseStorage() throws {
        let leaseRoot = tempDir.appendingPathComponent("leases-\(WorkerDriverMode.sandboxedWorkspace)", isDirectory: true)
        let legacy = leaseRoot.appendingPathComponent(".attestation", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try "exposed".write(to: legacy.appendingPathComponent("key"), atomically: true, encoding: .utf8)
        _ = try makeDaemon(driver: .sandboxedWorkspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testReadyFileRuleExposesOnlyThatFile() throws {
        let leaseRoot = tempDir.appendingPathComponent("leases", isDirectory: true)
        let attestation = tempDir.appendingPathComponent("leases-attestation", isDirectory: true)
        let shared = tempDir.appendingPathComponent("shared", isDirectory: true)
        for directory in [leaseRoot, attestation, shared] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let ready = shared.appendingPathComponent("ready.json").path
        let neighbor = shared.appendingPathComponent("neighbor").path
        try "NEIGHBOR".write(toFile: neighbor, atomically: true, encoding: .utf8)
        // The base profile alone, as printed by `mac-runner sandbox-profile`, must cover the key directory.
        let base = try WorkerSandbox.generateSeatbeltProfile(config: WorkerSandboxConfig(leaseDataRoot: leaseRoot.path))
        let key = attestation.appendingPathComponent("key").path
        let keyWrite = try WorkerSandbox.runSandboxed(
            profileContent: base, executablePath: "/bin/sh", arguments: ["-c", "echo ok > '\(key)'"]
        )
        XCTAssertEqual(keyWrite.exitCode, 0, keyWrite.output)

        let profile = try base + WorkerSandbox.readyFileRule(for: ready)
        let write = try WorkerSandbox.runSandboxed(
            profileContent: profile,
            executablePath: "/bin/sh",
            arguments: ["-c", "echo ok > '\(ready).tmp' && mv '\(ready).tmp' '\(ready)' && cat '\(ready)'"]
        )
        XCTAssertEqual(write.exitCode, 0, write.output)
        // `/tmp` is itself a symlink, and is where ready files usually go.
        let inTmp = "/tmp/mac-runner-ready-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: inTmp) }
        let tmpWrite = try WorkerSandbox.runSandboxed(
            profileContent: base + WorkerSandbox.readyFileRule(for: inTmp),
            executablePath: "/bin/sh",
            arguments: ["-c", "echo ok > '\(inTmp).tmp' && mv '\(inTmp).tmp' '\(inTmp)'"]
        )
        XCTAssertEqual(tmpWrite.exitCode, 0, tmpWrite.output)
        let read = try WorkerSandbox.runSandboxed(profileContent: profile, executablePath: "/bin/cat", arguments: [neighbor])
        XCTAssertNotEqual(read.exitCode, 0)
        XCTAssertFalse(read.output.contains("NEIGHBOR"))
    }

    // MARK: - Helpers

    private func groupID(_ url: URL) throws -> gid_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        return info.st_gid
    }

    private func makeDaemon(driver: WorkerDriverMode) throws -> WorkerDaemon {
        try WorkerDaemon(
            config: WorkerDaemonConfig(
                backendURL: URL(string: "https://api.ditto.network")!,
                apiToken: "ditto_posture_token",
                driver: driver,
                leaseRoot: tempDir.appendingPathComponent("leases-\(driver)").path,
                allowDevAttestation: true
            ),
            logger: { _ in }
        )
    }
}
