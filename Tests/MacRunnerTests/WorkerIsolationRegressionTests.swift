import Darwin
import Foundation
import XCTest
@testable import MacRunner

/// Behavioral regression tests for per-lease `exec` isolation in `mac-runner worker`.
/// Everything here runs unprivileged against real `/usr/bin/sandbox-exec` children.
final class WorkerIsolationRegressionTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ditto-worker-isolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Seatbelt profile integrity

    func testExecutableNameCannotInjectSeatbeltRulesToReadSiblingLease() async throws {
        let executor = try makeExecutor("sbpl-injection")
        let victimSecret = try await seedLease("lease-victim", on: executor, file: "secret.txt", contents: "VICTIM_SECRET")
        _ = await run(executor, lease: "lease-attacker", argv: ["/usr/bin/true"])

        // Control: a plain cross-lease read is denied by the per-lease profile.
        let control = await run(executor, lease: "lease-attacker", argv: ["/bin/cat", victimSecret])
        XCTAssertFalse(stdout(control).contains("VICTIM_SECRET"), "Baseline Seatbelt confinement must hold")

        // The quoted path closes the `(literal "...")` form and appends a subpath grant.
        let victimBase = try await executor.leaseBaseDirectory(for: "lease-victim")
        let attackerWork = try await executor.leaseWorkDirectory(for: "lease-attacker")
        let payload = "x\")(subpath \"\(victimBase)\")(literal \"y"
        let script = URL(fileURLWithPath: attackerWork + "/" + payload)
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n/bin/cat '\(victimSecret)'\n".write(to: script, atomically: true, encoding: .utf8)
        XCTAssertEqual(Darwin.chmod(script.path, 0o700), 0)

        let injected = await run(executor, lease: "lease-attacker", argv: ["./" + payload])
        XCTAssertFalse(
            stdout(injected).contains("VICTIM_SECRET"),
            "An executable name must never widen the Seatbelt profile to a sibling lease"
        )
        XCTAssertEqual(injected.status, "failed")
    }

    func testProfileGeneratorRejectsUnsafeExecutablePaths() throws {
        let leaseDir = tempDir.appendingPathComponent("lease", isDirectory: true)
        try FileManager.default.createDirectory(at: leaseDir, withIntermediateDirectories: true)
        for unsafe in ["/tmp/a\"b", "/tmp/a(b", "/tmp/a)b", "/tmp/a\\b", "/tmp/a\nb", "/tmp/a\n", "/tmp/a;b", "relative"] {
            XCTAssertThrowsError(
                try SandboxedWorkspaceExecutor.generateLeaseExecSeatbeltProfile(leaseDir: leaseDir.path, executablePath: unsafe),
                "Must reject \(unsafe.debugDescription)"
            )
        }
        XCTAssertNoThrow(
            try SandboxedWorkspaceExecutor.generateLeaseExecSeatbeltProfile(leaseDir: leaseDir.path, executablePath: "/bin/echo")
        )
    }

    func testSeatbeltProfileIsNeverStagedWhereTheTenantCanWrite() async throws {
        let executor = try makeExecutor("profile-staging")
        let outcome = await run(executor, lease: "lease-a", argv: ["/bin/ls", "-aR", ".."])
        XCTAssertEqual(outcome.status, "completed", outcome.error ?? "")
        XCTAssertFalse(stdout(outcome).contains(".sb"), "Profile must not be visible in the lease: \(stdout(outcome))")
    }

    // MARK: - Executable allowlist

    func testExecRejectsExecutablesOutsideOwnLeaseAndSystemPaths() async throws {
        let root = tempDir.appendingPathComponent("exec-allowlist", isDirectory: true)
        let executor = try SandboxedWorkspaceExecutor(leaseRoot: root.path, maxSlots: 2, enforceSeatbeltOnExec: true)
        let sibling = try await seedLease("lease-b", on: executor, file: "tool.sh", contents: "#!/bin/sh\necho LEAKED\n")
        XCTAssertEqual(Darwin.chmod(sibling, 0o700), 0)
        let hostTool = root.appendingPathComponent("host-tool.sh")
        try "#!/bin/sh\necho LEAKED\n".write(to: hostTool, atomically: true, encoding: .utf8)
        XCTAssertEqual(Darwin.chmod(hostTool.path, 0o700), 0)

        for path in [sibling, hostTool.path] {
            let outcome = await run(executor, lease: "lease-a", argv: [path])
            XCTAssertEqual(outcome.status, "failed", "Must refuse \(path)")
            XCTAssertFalse(stdout(outcome).contains("LEAKED"))
        }

        // The lease's own tools and system binaries keep working.
        let own = try await seedLease("lease-a", on: executor, file: "own.sh", contents: "#!/bin/sh\necho OWN_OK\n")
        XCTAssertEqual(Darwin.chmod(own, 0o700), 0)
        for argv in [[own], ["/work/own.sh"], ["./own.sh"], ["own.sh"], ["/bin/echo", "OWN_OK"], ["echo", "OWN_OK"]] {
            let outcome = await run(executor, lease: "lease-a", argv: argv)
            XCTAssertEqual(stdout(outcome), "OWN_OK\n", "\(argv): \(outcome.error ?? "")")
        }
    }

    // MARK: - Descendant teardown

    func testDetachedDescendantsDoNotSurviveExec() async throws {
        let executor = try makeExecutor("descendants")
        // Two tenant daemons: one stays in the process group, one escapes it with setsid().
        let script = """
        ( /bin/sleep 60 </dev/null >/dev/null 2>&1 & echo $! > grouped.pid )
        /usr/bin/perl -MPOSIX -e 'if (fork() == 0) { POSIX::setsid(); if (fork() == 0) { open(F, ">", "detached.pid"); print F $$; close F; open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null"); sleep 60; } exit 0; } wait;'
        while [ ! -s detached.pid ]; do :; done
        """
        let outcome = await run(executor, lease: "lease-a", argv: ["/bin/sh", "-c", script])
        XCTAssertEqual(outcome.status, "completed", outcome.error ?? "")
        let work = try await executor.leaseWorkDirectory(for: "lease-a")
        for name in ["grouped.pid", "detached.pid"] {
            let text = try String(contentsOfFile: work + "/" + name, encoding: .utf8)
            let pid = try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), "\(name): \(text)")
            let alive = Darwin.kill(pid, 0) == 0
            if alive { _ = Darwin.kill(pid, SIGKILL) }
            XCTAssertFalse(alive, "\(name) descendant outlived exec")
        }
    }

    func testExecFailsClosedUntilLeftoverProcessesAreGone() async throws {
        // With no time allowed, the first scan finds the leftover process and cannot confirm its death.
        let executor = try SandboxedWorkspaceExecutor(
            leaseRoot: tempDir.appendingPathComponent("leftovers", isDirectory: true).path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true,
            tenantCleanupTimeout: 0
        )
        let leftover = await run(executor, lease: "lease-a", argv: ["/bin/sh", "-c", "/bin/sleep 60 </dev/null >/dev/null 2>&1 &"])
        XCTAssertEqual(leftover.status, "failed", "Unconfirmed cleanup must not be reported as success")

        try await Task.sleep(for: .milliseconds(300))
        let next = await run(executor, lease: "lease-a", argv: ["/bin/echo", "ok"])
        XCTAssertEqual(next.status, "completed", next.error ?? "")
    }

    // MARK: - Lease identity binding

    func testLeaseIDCannotNameHiddenWorkerDirectories() {
        for bad in [".attestation", ".hidden", "..", "."] {
            XCTAssertThrowsError(try SandboxedWorkspaceExecutor.validateLeaseID(bad), bad)
        }
        XCTAssertNoThrow(try SandboxedWorkspaceExecutor.validateLeaseID("3f2b1c9e-0000-4000-8000-000000000001"))
    }

    func testJobPayloadCannotRetargetAnotherLease() async throws {
        let executor = try makeExecutor("payload-binding")
        let secret = try await seedLease("lease-b", on: executor, file: "secret.txt", contents: "B_SECRET")
        let extras: [(String, [String: WorkerJSONValue])] = [
            ("start_vm", [:]),
            ("read_file", ["path": .string("secret.txt")]),
            ("write_file", ["path": .string("secret.txt"), "dataBase64": .string("AAAA")]),
            ("exec", ["argv": .array([.string("/bin/cat"), .string("secret.txt")])]),
            ("stop_vm", [:]),
            ("delete_vm", [:])
        ]
        for (kind, extra) in extras {
            var payload = extra
            payload["leaseId"] = .string("lease-b")
            let outcome = await executor.execute(job: makeJob(lease: "lease-a", kind: kind, payload: payload))
            XCTAssertEqual(outcome.status, "failed", "\(kind) must reject a mismatched payload leaseId")
        }
        XCTAssertEqual(try String(contentsOfFile: secret, encoding: .utf8), "B_SECRET")

        let vmExecutor = try VirtualizationWorkerExecutor(maxSlots: 1, baseImagePath: "/nonexistent.img")
        for kind in ["start_vm", "stop_vm", "delete_vm"] {
            let outcome = await vmExecutor.execute(
                job: makeJob(lease: "lease-a", kind: kind, payload: ["leaseId": .string("lease-b")])
            )
            XCTAssertEqual(outcome.status, "failed", kind)
            XCTAssertTrue(outcome.error?.contains("does not match") == true, "\(kind): \(outcome.error ?? "nil")")
        }
    }

    // MARK: - Driver / access-policy admission

    func testPublicPoolRequiresVirtualizationDriver() throws {
        let env = ["DITTO_API_TOKEN": "ditto_public_pool_driver_token"]
        let base = ["--backend-url", "https://api.ditto.network", "--access-policy", "public_pool", "--accept-compute-risks"]
        if case .success = WorkerCommand.parse(base + ["--driver", "sandboxed-workspace"], environment: env) {
            XCTFail("public_pool must not accept --driver sandboxed-workspace")
        }
        XCTAssertNoThrow(try WorkerCommand.parse(base + ["--driver", "virtualization"], environment: env).get())

        let config = WorkerDaemonConfig(
            backendURL: URL(string: "https://api.ditto.network")!,
            apiToken: "ditto_public_pool_driver_token",
            accessPolicy: .publicPool,
            driver: .sandboxedWorkspace,
            leaseRoot: tempDir.appendingPathComponent("pool").path
        )
        XCTAssertThrowsError(try WorkerDaemon(config: config, logger: { _ in }))
    }

    // MARK: - Provisioning script

    func testDaemonSetupScriptNeverRecursivelyChownsServiceUserDirectories() throws {
        let script = try WorkerSandbox.generateDaemonBundle().setupScript
        XCTAssertFalse(script.contains("chown -R"), "Root chown -R re-owns hard-linked files planted by the service user")
        XCTAssertTrue(script.contains("chown -h"))
        // The service user can swap entries inside the lease root, so root must not act on them.
        for line in script.split(separator: "\n") where line.contains("${LEASE_ROOT}/") {
            XCTAssertTrue(line.hasPrefix("/usr/bin/sudo -n -u \"${SERVICE_USER}\" "), String(line))
        }
        let file = tempDir.appendingPathComponent("setup.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(try ProcessExecutor.run("/bin/zsh", arguments: ["-n", file.path]).succeeded)
    }

    // MARK: - Helpers

    private func makeExecutor(_ name: String) throws -> SandboxedWorkspaceExecutor {
        try SandboxedWorkspaceExecutor(
            leaseRoot: tempDir.appendingPathComponent(name, isDirectory: true).path,
            maxSlots: 2,
            enforceSeatbeltOnExec: true
        )
    }

    private func seedLease(
        _ lease: String,
        on executor: SandboxedWorkspaceExecutor,
        file: String,
        contents: String
    ) async throws -> String {
        let started = await executor.execute(job: makeJob(lease: lease, kind: "start_vm", payload: [:]))
        XCTAssertEqual(started.status, "completed", started.error ?? "")
        let path = try await executor.leaseWorkDirectory(for: lease) + "/" + file
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func run(_ executor: SandboxedWorkspaceExecutor, lease: String, argv: [String]) async -> WorkerJobOutcome {
        await executor.execute(job: makeJob(lease: lease, kind: "exec", payload: [
            "argv": .array(argv.map { .string($0) }),
            "timeoutSeconds": .int(10)
        ]))
    }

    private func stdout(_ outcome: WorkerJobOutcome) -> String {
        guard case .object(let object) = outcome.result, case .string(let text) = object["stdout"] else { return "" }
        return text
    }

    private func makeJob(lease: String, kind: String, payload: [String: WorkerJSONValue]) -> MacComputeJobView {
        MacComputeJobView(
            id: UUID().uuidString,
            leaseId: lease,
            nodeId: "node-1",
            kind: kind,
            state: "claimed",
            payload: .object(payload)
        )
    }
}
